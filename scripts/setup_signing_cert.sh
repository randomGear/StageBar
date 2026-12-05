#!/bin/bash
# 生成并安装 StageBar 的固定自签名代码签名证书（CN = StageBar Dev Signer），
# 供本地 ./build_app.sh 与 GitHub Actions 发布签名共用。
#
# 解决的问题：ad-hoc 签名（codesign -s -）每次重新编译后签名身份都会变化，macOS 会随之重置
# 辅助功能 / 屏幕录制等授权；固定证书的「指定要求」跨版本不变，覆盖安装或应用内更新后权限保留。
#
# 用法：
#   scripts/setup_signing_cert.sh            生成证书并导入登录钥匙串，信任用于代码签名
#   scripts/setup_signing_cert.sh --force    证书已存在时删除旧的重新生成（旧证书签名的安装需重新授权一次）
#   SIGN_P12_OUT=~/stagebar-signing.p12 scripts/setup_signing_cert.sh --force
#                                            额外保留一份 .p12，用于 GitHub Actions Secrets
#
# 环境变量：
#   SIGN_KEYCHAIN            目标钥匙串路径（默认 login.keychain-db）
#   SIGN_KEYCHAIN_PASSWORD   非登录钥匙串的密码；提供后会写入分区列表，codesign 取用私钥时不再弹窗
#   SIGN_CERT_DAYS           有效期天数（默认 3650）
#   SIGN_P12_OUT             若设置，把导出的 .p12 复制到该路径（默认随临时目录删除，私钥不落盘）
#   SIGN_SKIP_TRUST          设为 1 时跳过「信任用于代码签名」
#
# 私钥只存在于钥匙串与（可选的）SIGN_P12_OUT 文件里；.p12 / .pem / .key 已被 .gitignore 忽略，切勿提交。

set -euo pipefail

CERT_NAME="StageBar Dev Signer"
KEYCHAIN="${SIGN_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
KEYCHAIN_PASSWORD="${SIGN_KEYCHAIN_PASSWORD:-}"
CERT_DAYS="${SIGN_CERT_DAYS:-3650}"
P12_OUT="${SIGN_P12_OUT:-}"
SKIP_TRUST="${SIGN_SKIP_TRUST:-0}"
FORCE=0

for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    -h|--help)
      sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "未知参数：${arg}（可用：--force）" >&2
      exit 2
      ;;
  esac
done

for tool in openssl security codesign mktemp; do
  command -v "$tool" >/dev/null 2>&1 || { echo "缺少命令：$tool" >&2; exit 1; }
done

# 临时目录权限 700，退出时（无论成败）整体删除，私钥不残留
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/stagebar-signing.XXXXXX")"
cleanup() { rm -rf "$WORK_DIR"; }
trap cleanup EXIT

KEY_PEM="$WORK_DIR/signing-key.pem"
CERT_PEM="$WORK_DIR/signing-cert.pem"
CERT_DER="$WORK_DIR/signing-cert.der"
P12_FILE="$WORK_DIR/signing-cert.p12"

# 生成用的 openssl 配置写成文件：-addext 只有 OpenSSL 3 支持，系统自带的是 LibreSSL。
cat > "$WORK_DIR/openssl.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3_code_sign
prompt = no

[dn]
CN = ${CERT_NAME}
O = StageBar (self-signed)

[v3_code_sign]
basicConstraints = CA:false
keyUsage = digitalSignature
extendedKeyUsage = codeSigning
subjectKeyIdentifier = hash
EOF

echo "==> 目标钥匙串：$KEYCHAIN"
if ! security show-keychain-info "$KEYCHAIN" >/dev/null 2>&1; then
  echo "error: 找不到钥匙串「${KEYCHAIN}」。" >&2
  echo "       非登录钥匙串请先创建：security create-keychain -p <密码> \"$KEYCHAIN\"" >&2
  exit 1
fi

# ── 已有同名证书 ─────────────────────────────────────────────────────────
if security find-certificate -c "$CERT_NAME" "$KEYCHAIN" >/dev/null 2>&1; then
  if [[ "$FORCE" -ne 1 ]]; then
    echo ""
    echo "钥匙串里已经有一张「${CERT_NAME}」，没有改动任何东西。"
    echo "  - 直接用它签名：./build_app.sh（会自动检测到这张证书）"
    echo "  - 重新生成：     scripts/setup_signing_cert.sh --force"
    echo "    （证书更换后，旧证书签名的 StageBar 需要重新授予一次辅助功能 / 屏幕录制权限）"
    exit 0
  fi
  echo "==> --force：移除已有的「${CERT_NAME}」..."
  # 先按身份删（证书 + 私钥）；私钥丢失或证书失效时 find-identity 列不出来，再逐张删同名证书兜底
  hashes="$(security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -F "\"$CERT_NAME\"" | awk '{print $2}' || true)"
  for hash in $hashes; do
    security delete-identity -Z "$hash" "$KEYCHAIN" >/dev/null 2>&1 || true
  done
  while security delete-certificate -c "$CERT_NAME" "$KEYCHAIN" >/dev/null 2>&1; do :; done
fi

# ── 生成证书与临时 .p12 ──────────────────────────────────────────────────
echo "==> 生成自签名代码签名证书（$CERT_DAYS 天）..."
openssl req -x509 -new -newkey rsa:2048 -nodes \
  -keyout "$KEY_PEM" -out "$CERT_PEM" -days "$CERT_DAYS" \
  -config "$WORK_DIR/openssl.cnf" >/dev/null 2>&1
openssl x509 -in "$CERT_PEM" -outform DER -out "$CERT_DER"

# 必须用传统的 PBE-SHA1-3DES + SHA1 摘要：macOS 的 `security import` 只认这一种（实测 macOS 26 上
# OpenSSL 3 的默认参数与 AES-256 变体都报 MAC verification failed）。这是归档格式的加密，
# 只影响 .p12 这一个临时文件，与代码签名本身的强度无关。
P12_PASSWORD="$(openssl rand -hex 24)"
openssl pkcs12 -export -out "$P12_FILE" -inkey "$KEY_PEM" -in "$CERT_PEM" \
  -passout "pass:$P12_PASSWORD" -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1

# ── 导入钥匙串 ───────────────────────────────────────────────────────────
echo "==> 导入钥匙串..."
security import "$P12_FILE" -k "$KEYCHAIN" -P "$P12_PASSWORD" \
  -T /usr/bin/codesign -T /usr/bin/security >/dev/null
if [[ -n "$KEYCHAIN_PASSWORD" ]]; then
  # 登录钥匙串没有密码可用，首次 codesign 会在「钥匙串访问」弹窗里点一次「始终允许」即可
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" >/dev/null
fi

# ── 信任用于代码签名 ─────────────────────────────────────────────────────
# 自签名证书必须被信任，codesign 才认这个身份（否则 security find-identity -v 里看不到它）。
TRUSTED=0
if [[ "$SKIP_TRUST" == "1" ]]; then
  echo "==> 已按 SIGN_SKIP_TRUST=1 跳过「信任用于代码签名」"
elif security add-trusted-cert -r trustRoot -p codeSign "$CERT_DER" >/dev/null 2>&1; then
  TRUSTED=1
  echo "==> 已信任「${CERT_NAME}」用于代码签名"
else
  echo "==> [注意] 未能自动写入信任设置（系统拒绝了授权，或当前会话没有图形界面）。"
fi
if [[ "$TRUSTED" -ne 1 ]] && security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -qF "\"$CERT_NAME\""; then
  TRUSTED=1
fi
if [[ "$TRUSTED" -ne 1 ]]; then
  cat <<EOF

   请手动信任一次（只需做一次）：
     打开「钥匙串访问」→ 登录 → 类别「证书」→ 双击「${CERT_NAME}」
     → 展开「信任」→「使用此证书时」/「代码签名」选「始终信任」，关闭窗口后输入密码确认。

EOF
fi

# ── 校验 ─────────────────────────────────────────────────────────────────
echo "==> 校验..."
security find-certificate -c "$CERT_NAME" -Z "$KEYCHAIN" 2>/dev/null | grep -E '"labl"|SHA-256' | sed 's/^/    /'
if security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -qF "\"$CERT_NAME\""; then
  echo "    ✓ 「${CERT_NAME}」已是有效的代码签名身份"
else
  echo "    ✗ 「${CERT_NAME}」尚未成为有效的代码签名身份（见上面的信任说明）"
fi

# ── 可选：保留 .p12 供 CI 使用 ───────────────────────────────────────────
if [[ -n "$P12_OUT" ]]; then
  mkdir -p "$(dirname "$P12_OUT")"
  cp "$P12_FILE" "$P12_OUT"
  chmod 600 "$P12_OUT"
  echo "==> 已导出 .p12（权限 600）：$P12_OUT"
  echo "    .p12 密码：$P12_PASSWORD"
  echo "    这个文件含私钥，请妥善保存，不要提交进仓库。"
fi

cat <<EOF

──────────────────────────────────────────────────────────────────────
 本地签名：直接运行 ./build_app.sh，会自动检测并使用「${CERT_NAME}」。
           首次签名若弹出钥匙串授权窗口，请点「始终允许」。

 GitHub Actions 发布签名版（仓库 Settings → Secrets and variables → Actions）：
   SIGN_CERT_BASE64    base64 -i <上面导出的 .p12> | pbcopy
   SIGN_CERT_PASSWORD  导出 .p12 时打印的密码
   SIGN_IDENTITY       StageBar Dev Signer
   配好后给仓库打 v* 标签，release.yml 会用这张证书签名 Release 产物；
   没有配置这些 Secret 时，工作流自动退回 ad-hoc 签名，不会失败。
──────────────────────────────────────────────────────────────────────
EOF
