#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Inkfall"
APP_BUNDLE="/Applications/${APP_NAME}.app"
RELEASE_DIR="${ROOT_DIR}/.release-local"
case "${1:-}" in
  ""|--notarize|--package) ;;
  *) echo "用法：$0 [--notarize|--package]" >&2; exit 2 ;;
esac
if [[ "${1:-}" != --package && -f "${RELEASE_DIR}/signing.env" ]]; then
  source "${RELEASE_DIR}/signing.env"
fi
if [[ "${1:-}" == --package ]]; then
  SIGN_IDENTITY=-
elif [[ "${1:-}" == --notarize ]]; then
  : "${RELEASE_SIGN_IDENTITY:?缺少本机签名证书名}" "${RELEASE_SIGN_KEYCHAIN:?缺少签名钥匙串路径}" "${RELEASE_NOTARY_PROFILE:?缺少公证配置名}"
  SIGN_IDENTITY="$RELEASE_SIGN_IDENTITY"
elif [[ -z "${SIGN_IDENTITY:-}" ]]; then
  SIGN_IDENTITY="${RELEASE_SIGN_IDENTITY:-}"
  if [[ -z "$SIGN_IDENTITY" ]]; then
    AUTO_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 "Apple Development" | sed -E 's/.*"([^"]+)".*/\1/' || true)"
    SIGN_IDENTITY="${AUTO_IDENTITY:--}"
  fi
fi
TMP_BUILD_DIR="$(mktemp -d -t Inkfall-build)"
trap 'rm -rf "$TMP_BUILD_DIR"' EXIT

mkdir -p "${TMP_BUILD_DIR}/${APP_NAME}.app/Contents/MacOS"
mkdir -p "${TMP_BUILD_DIR}/${APP_NAME}.app/Contents/Resources"

echo "正在编译 ${APP_NAME} (arm64)..."
swiftc \
  -target arm64-apple-macosx14.0 \
  -O \
  -framework AppKit \
  -framework SwiftUI \
  -framework CoreBluetooth \
  -framework IOKit \
  -framework ApplicationServices \
  -framework Speech \
  -framework AVFoundation \
  "${ROOT_DIR}"/Sources/Inkfall/*.swift \
  -o "${TMP_BUILD_DIR}/${APP_NAME}.app/Contents/MacOS/${APP_NAME}"

cp "${ROOT_DIR}/Resources/Info.plist" "${TMP_BUILD_DIR}/${APP_NAME}.app/Contents/Info.plist"
cp -R "${ROOT_DIR}/Resources/"*.lproj "${TMP_BUILD_DIR}/${APP_NAME}.app/Contents/Resources/"

app_path="${TMP_BUILD_DIR}/${APP_NAME}.app"
if [[ -z "${1:-}" ]]; then
  installed="$APP_BUNDLE"
  [[ -d "$installed" ]] || installed="/Applications/ChromecastRemoteBridge.app"
  if [[ -d "$installed" && "$(plutil -extract CFBundleIdentifier raw "$installed/Contents/Info.plist" 2>/dev/null || true)" == "com.marzer.chromecast-remote-bridge" ]]; then
    # 本机覆盖升级沿用已授权的应用标识，发行包始终使用新标识。
    plutil -replace CFBundleIdentifier -string com.marzer.chromecast-remote-bridge "$app_path/Contents/Info.plist"
  fi
fi
if [[ -d "${ROOT_DIR}/Resources/AppIcon.icon" ]] && xcrun --find actool >/dev/null 2>&1; then
  echo "正在编译应用图标..."
  if ! icon_log="$(xcrun actool "${ROOT_DIR}/Resources/AppIcon.icon" \
    --compile "${app_path}/Contents/Resources" \
    --optimization space \
    --output-format human-readable-text \
    --warnings --errors \
    --output-partial-info-plist "${TMP_BUILD_DIR}/icon-partial.plist" \
    --app-icon AppIcon \
    --include-all-app-icons \
    --enable-on-demand-resources NO \
    --development-region zh_CN \
    --target-device mac \
    --minimum-deployment-target 14.0 \
    --platform macosx 2>&1)"; then
    echo "$icon_log" >&2
    exit 1
  fi
elif [[ -f "${ROOT_DIR}/Resources/AppIcon.icns" ]]; then
  cp "${ROOT_DIR}/Resources/AppIcon.icns" "${app_path}/Contents/Resources/AppIcon.icns"
  plutil -remove CFBundleIconName "${app_path}/Contents/Info.plist" >/dev/null 2>&1 || true
fi
bash "${ROOT_DIR}/scripts/build_qwen_runtime.sh" "$app_path"
echo "正在签名..."
sign_args=(--force --sign "$SIGN_IDENTITY")
if [[ "$SIGN_IDENTITY" != - && "$SIGN_IDENTITY" == "${RELEASE_SIGN_IDENTITY:-}" && -n "${RELEASE_SIGN_KEYCHAIN:-}" ]]; then
  sign_args+=(--options runtime --timestamp --keychain "$RELEASE_SIGN_KEYCHAIN")
fi
for library in "$app_path"/Contents/Frameworks/MLX.framework "$app_path"/Contents/Frameworks/*.dylib; do
  codesign "${sign_args[@]}" "$library"
done
codesign "${sign_args[@]}" "$app_path"
codesign --verify --deep --strict "$app_path"

if [[ "${1:-}" == --notarize || "${1:-}" == --package ]]; then
  version="$(plutil -extract CFBundleShortVersionString raw -o - "$app_path/Contents/Info.plist")"
  release_work="$TMP_BUILD_DIR"
  if [[ "$1" == --notarize ]]; then release_work="$(mktemp -d "${RELEASE_DIR}/work.XXXXXXXX")"; fi
  image_name="${APP_NAME}-${version}-macOS-arm64.dmg"
  image_path="${release_work}/${image_name}"
  mkdir "${TMP_BUILD_DIR}/image"
  mv "$app_path" "${TMP_BUILD_DIR}/image/"
  ln -s /Applications "${TMP_BUILD_DIR}/image/Applications"
  hdiutil create -quiet -volname "$APP_NAME" -srcfolder "${TMP_BUILD_DIR}/image" -format ULMO "$image_path"
  if [[ "$1" == --package ]]; then
    hdiutil verify -quiet "$image_path"
    mkdir -p "${ROOT_DIR}/dist"
    install -S -m 644 "$image_path" "${ROOT_DIR}/dist/${APP_NAME}-macOS-arm64.dmg"
    exit 0
  fi
  codesign --force --timestamp --keychain "$RELEASE_SIGN_KEYCHAIN" --sign "$SIGN_IDENTITY" "$image_path"
  codesign --verify --strict "$image_path"
  xcrun notarytool submit "$image_path" --keychain-profile "$RELEASE_NOTARY_PROFILE" --output-format plist > "$release_work/submission.plist"
  submission="$(plutil -extract id raw -o - "$release_work/submission.plist")"
  echo "已提交 Apple 公证 $submission"
  xcrun notarytool wait "$submission" --keychain-profile "$RELEASE_NOTARY_PROFILE" --output-format plist > "$release_work/status.plist"
  status="$(plutil -extract status raw -o - "$release_work/status.plist")"
  if [[ "$status" != Accepted ]]; then
    xcrun notarytool log "$submission" --keychain-profile "$RELEASE_NOTARY_PROFILE" "$release_work/notary-log.json"
    echo "公证状态 $status，诊断文件位于 $release_work" >&2
    exit 1
  fi
  xcrun stapler staple "$image_path"
  xcrun stapler validate "$image_path"
  spctl --assess --type open --context context:primary-signature "$image_path"
  mv "$image_path" "${RELEASE_DIR}/$image_name"
  echo "公证安装包：${RELEASE_DIR}/$image_name"
  exit 0
fi

echo "正在覆盖安装到 ${APP_BUNDLE}..."
xcrun swift "${ROOT_DIR}/scripts/install_app.swift" "$app_path" "$APP_BUNDLE"
