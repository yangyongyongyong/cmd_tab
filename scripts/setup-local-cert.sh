#!/bin/zsh
set -euo pipefail

cert_name="${1:-CmdTab Local Code Signing}"
keychain_path="$HOME/Library/Keychains/login.keychain-db"

# 检查指定名称的代码签名证书是否已经存在且受信任。
has_valid_cert() {
  security find-identity -v -p codesigning "$keychain_path" 2>/dev/null | grep -Fq "\"$cert_name\""
}

# 检查登录钥匙串中是否已有同名证书（可能尚未设置信任）。
has_any_cert() {
  security find-certificate -c "$cert_name" "$keychain_path" >/dev/null 2>&1
}

if has_valid_cert; then
  print "本地代码签名证书已就绪: $cert_name"
  exit 0
fi

tmp_dir="$(mktemp -d)"
cleanup() {
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

cfg_file="$tmp_dir/cert.cnf"
key_file="$tmp_dir/key.pem"
crt_file="$tmp_dir/crt.pem"
p12_file="$tmp_dir/cert.p12"
p12_pass="cmdtab-local-cert"

if has_any_cert; then
  print "检测到钥匙串中已存在「$cert_name」但尚未受信任，导出证书并配置信任..."
  security find-certificate -c "$cert_name" -p "$keychain_path" > "$crt_file"
else
  cat << EOF_CFG > "$cfg_file"
[req]
distinguished_name = dn
x509_extensions = v3_ext
prompt = no

[dn]
CN = $cert_name

[v3_ext]
keyUsage = digitalSignature
extendedKeyUsage = codeSigning
basicConstraints = CA:false
EOF_CFG

  print "正在生成本地代码签名证书: $cert_name"
  openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$key_file" \
    -out "$crt_file" \
    -days 3650 \
    -config "$cfg_file" >/dev/null 2>&1

  # OpenSSL 3+/4+ 默认加密算法与 macOS Keychain 不兼容，优先使用 -legacy；LibreSSL 则直接导出。
  if ! openssl pkcs12 -export -legacy \
    -out "$p12_file" \
    -inkey "$key_file" \
    -in "$crt_file" \
    -passout "pass:$p12_pass" >/dev/null 2>&1; then
    openssl pkcs12 -export \
      -out "$p12_file" \
      -inkey "$key_file" \
      -in "$crt_file" \
      -passout "pass:$p12_pass" >/dev/null 2>&1
  fi

  print "正在导入证书到登录钥匙串（如弹出提示请确认允许）..."
  security import "$p12_file" \
    -k "$keychain_path" \
    -P "$p12_pass" \
    -T /usr/bin/codesign \
    -T /usr/bin/security >/dev/null
fi

print "正在将该证书设为本地代码签名受信任根证书（系统会弹出授权确认）..."
security add-trusted-cert -r trustRoot -p codeSign -k "$keychain_path" "$crt_file"

if has_valid_cert; then
  # 从 ad-hoc 切换到本地证书签名时，清理可能残留的旧 cdhash TCC 记录。
  /usr/bin/tccutil reset Accessibility com.luca.cmdtab >/dev/null 2>&1 || true
  /usr/bin/tccutil reset ListenEvent com.luca.cmdtab >/dev/null 2>&1 || true
  print "证书配置成功！后续构建与安装将自动使用「$cert_name」签名，本机重编译不再要求重新授权辅助功能。"
else
  print "证书已导入但尚未生效，请在「钥匙串访问」中确认「$cert_name」的“代码签名”信任设为“始终信任”。" >&2
  exit 1
fi
