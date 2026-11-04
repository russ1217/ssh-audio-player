#!/usr/bin/env bash
# 生成 Android 正式签名用的 keystore 与 android/key.properties。
# 密码在本终端交互输入，不会回显、不会写入任何被 git 跟踪的文件。
set -euo pipefail

cd "$(dirname "$0")/.."

KEYSTORE_DIR="android/app"
KEYSTORE_NAME="upload-keystore.jks"
KEYSTORE="$KEYSTORE_DIR/$KEYSTORE_NAME"
PROPS="android/key.properties"

command -v keytool >/dev/null 2>&1 || {
  echo "错误：未找到 keytool，请先安装 JDK（17 及以上）" >&2
  exit 1
}

if [ -f "$KEYSTORE" ]; then
  echo "错误：$KEYSTORE 已存在。" >&2
  echo "如需重新生成，请先自行备份并删除该文件后再运行本脚本。" >&2
  exit 1
fi

read -rsp "请输入 keystore 密码（至少 6 位）: " PW
echo
read -rsp "请再次输入密码: " PW2
echo

if [ "$PW" != "$PW2" ]; then
  echo "错误：两次输入的密码不一致" >&2
  exit 1
fi

if [ "${#PW}" -lt 6 ]; then
  echo "错误：密码至少 6 位" >&2
  exit 1
fi

read -rp "密钥别名 [upload]: " ALIAS
ALIAS="${ALIAS:-upload}"
read -rp "证书姓名 CN [SSH Audio Player]: " CN
CN="${CN:-SSH Audio Player}"
read -rp "组织 O [russ1217]: " ORG
ORG="${ORG:-russ1217}"
read -rp "国家代码 C [CN]: " COUNTRY
COUNTRY="${COUNTRY:-CN}"

keytool -genkeypair -v \
  -keystore "$KEYSTORE" \
  -storetype PKCS12 \
  -keyalg RSA -keysize 2048 -validity 10000 \
  -alias "$ALIAS" \
  -dname "CN=$CN, O=$ORG, C=$COUNTRY" \
  -storepass "$PW" -keypass "$PW"

cat > "$PROPS" <<EOF
storePassword=$PW
keyPassword=$PW
keyAlias=$ALIAS
storeFile=$KEYSTORE_NAME
EOF

chmod 600 "$KEYSTORE" "$PROPS"

echo
echo "完成："
echo "  keystore    : $KEYSTORE"
echo "  properties  : $PROPS（已加入 .gitignore）"
echo
echo "重要提醒："
echo "  1. 请立刻把 $KEYSTORE 与密码备份到安全位置（密码管理器 + 离线副本）。"
echo "  2. keystore 或密码丢失后，将无法再签发可覆盖升级已安装应用的版本。"
echo "  3. 不要删除或提交这两个文件。"
