#!/bin/zsh
set -euo pipefail

repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
build_dir="$repo_dir/build"
app_bundle="$build_dir/CmdTab.app"
contents_dir="$app_bundle/Contents"
macos_dir="$contents_dir/MacOS"
resources_dir="$contents_dir/Resources"

sdk_path="$(xcrun --show-sdk-path)"
arch="$(uname -m)"

# 按优先级解析可用的代码签名身份：
# 1) 环境变量 CODESIGN_IDENTITY
# 2) 本地自签名证书 "CmdTab Local Code Signing"
# 3) 钥匙串中的 "Developer ID Application" 或 "Apple Development"
# 4) 回退为 ad-hoc 临时签名 "-"
resolve_codesign_identity() {
  if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    print -r -- "$CODESIGN_IDENTITY"
    return
  fi

  local valid_identities
  valid_identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"

  local local_cert="CmdTab Local Code Signing"
  if print -r -- "$valid_identities" | grep -Fq "\"$local_cert\""; then
    print -r -- "$local_cert"
    return
  fi

  local apple_identity
  apple_identity="$(print -r -- "$valid_identities" | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -n 1)"
  if [[ -n "$apple_identity" ]]; then
    print -r -- "$apple_identity"
    return
  fi

  apple_identity="$(print -r -- "$valid_identities" | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1)"
  if [[ -n "$apple_identity" ]]; then
    print -r -- "$apple_identity"
    return
  fi

  print -r -- "-"
}

rm -rf "$app_bundle"
mkdir -p "$macos_dir" "$resources_dir"

swift_files=(
  "$repo_dir"/Sources/CmdTab/App/*.swift
  "$repo_dir"/Sources/CmdTab/Core/*.swift
  "$repo_dir"/Sources/CmdTab/UI/*.swift
)

print "正在编译 CmdTab ($arch)..."
swiftc -O \
  -target "${arch}-apple-macos13.0" \
  -sdk "$sdk_path" \
  -framework Cocoa \
  -framework SwiftUI \
  -framework Combine \
  -framework Carbon \
  -framework ApplicationServices \
  -framework ServiceManagement \
  -framework UniformTypeIdentifiers \
  "${swift_files[@]}" \
  -o "$macos_dir/CmdTab"

cp "$repo_dir/Resources/Info.plist" "$contents_dir/Info.plist"
if [[ -f "$repo_dir/Resources/AppIcon.icns" ]]; then
  cp "$repo_dir/Resources/AppIcon.icns" "$resources_dir/AppIcon.icns"
fi

sign_identity="$(resolve_codesign_identity)"
if [[ "$sign_identity" == "-" ]]; then
  print "未检测到本地/开发者代码签名证书，使用 ad-hoc 临时签名（提示：运行 scripts/setup-local-cert.sh 后本机更新可免重授权）。"
  codesign --force --deep --sign - -i "com.luca.cmdtab" "$app_bundle"
elif [[ "$sign_identity" == Developer\ ID\ Application:* ]]; then
  print "使用正式发布证书签名: $sign_identity"
  codesign --force --deep --options runtime --timestamp --sign "$sign_identity" "$app_bundle"
else
  print "使用代码签名证书: $sign_identity"
  codesign --force --deep --sign "$sign_identity" "$app_bundle"
fi

print "构建完成: $app_bundle"
