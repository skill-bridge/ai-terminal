#!/usr/bin/env bash
# scripts/bundle.sh [debug|release] [--install]
# SwiftPM で AITerminal をビルドし、build/AITerminal.app を組み立てる。
set -euo pipefail

CONFIG="release"
INSTALL_APPS=0
for arg in "$@"; do
  case "$arg" in
    debug|release) CONFIG="$arg" ;;
    --install) INSTALL_APPS=1 ;;
    *) echo "error: unknown argument: $arg" >&2; exit 1 ;;
  esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GHOSTTY="$ROOT/vendor/ghostty"
export DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"

KIT="$ROOT/Frameworks/GhosttyKit.xcframework"
if [[ ! -f "$KIT/Info.plist" ]] || ! grep -q 'output_userdata' "$KIT"/macos-*/Headers/ghostty.h; then
  bash "$ROOT/scripts/bootstrap.sh"
fi

SDK_VER="$(xcrun --sdk macosx --show-sdk-version)"
SWIFT_SDK_FLAGS=(-Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$SDK_VER")

cd "$ROOT"
swift build "${SWIFT_SDK_FLAGS[@]}" -c "$CONFIG" --product AITerminal
BINDIR="$(swift build "${SWIFT_SDK_FLAGS[@]}" -c "$CONFIG" --show-bin-path)"
BIN="$BINDIR/AITerminal"

OUT="$ROOT/build/AITerminal.app"
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources/ghostty/themes"

cp "$BIN" "$OUT/Contents/MacOS/AITerminal"
cp -R "$GHOSTTY/zig-out/share/terminfo" "$OUT/Contents/Resources/terminfo"
cp -R "$GHOSTTY/zig-out/share/ghostty/shell-integration" "$OUT/Contents/Resources/ghostty/"
cp "$ROOT/Resources/themes/"* "$OUT/Contents/Resources/ghostty/themes/"
cp "$ROOT/LICENSE" "$ROOT/THIRD_PARTY_NOTICES.md" "$OUT/Contents/Resources/"

ICONSET="$ROOT/build/AITerminal.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$ROOT/Resources/AITerminal.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  sips -z "$((size * 2))" "$((size * 2))" "$ROOT/Resources/AITerminal.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$OUT/Contents/Resources/AITerminal.icns"

cat > "$OUT/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key><string>ja</string>
	<key>CFBundleExecutable</key><string>AITerminal</string>
	<key>CFBundleIconFile</key><string>AITerminal.icns</string>
	<key>CFBundleIdentifier</key><string>jp.skillbridge.ai-terminal</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>AI Terminal</string>
	<key>CFBundleDisplayName</key><string>AI Terminal</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>1.8.1</string>
	<key>CFBundleVersion</key><string>13</string>
	<key>CFBundleDocumentTypes</key>
	<array>
		<dict>
			<key>CFBundleTypeName</key><string>Folder</string>
			<key>CFBundleTypeRole</key><string>Editor</string>
			<key>LSHandlerRank</key><string>Alternate</string>
			<key>LSItemContentTypes</key><array><string>public.folder</string></array>
		</dict>
	</array>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSPrincipalClass</key><string>NSApplication</string>
	<key>NSSupportsAutomaticGraphicsSwitching</key><true/>
	<key>NSAppleEventsUsageDescription</key><string>ターミナル内のプログラムが AppleScript を実行するために使用します。</string>
	<key>NSAudioCaptureUsageDescription</key><string>ターミナル内のプログラムが音声入力を使用します。</string>
	<key>NSBluetoothAlwaysUsageDescription</key><string>ターミナル内のプログラムが Bluetooth を使用します。</string>
	<key>NSCalendarsUsageDescription</key><string>ターミナル内のプログラムがカレンダーへアクセスします。</string>
	<key>NSCameraUsageDescription</key><string>ターミナル内のプログラムがカメラを使用します。</string>
	<key>NSContactsUsageDescription</key><string>ターミナル内のプログラムが連絡先へアクセスします。</string>
	<key>NSLocalNetworkUsageDescription</key><string>ターミナル内のプログラムがローカルネットワークへアクセスします。</string>
	<key>NSLocationUsageDescription</key><string>ターミナル内のプログラムが位置情報を使用します。</string>
	<key>NSMicrophoneUsageDescription</key><string>ターミナル内のプログラムがマイクを使用します。</string>
	<key>NSPhotoLibraryUsageDescription</key><string>ターミナル内のプログラムが写真ライブラリへアクセスします。</string>
	<key>NSRemindersUsageDescription</key><string>ターミナル内のプログラムがリマインダーへアクセスします。</string>
	<key>NSSystemAdministrationUsageDescription</key><string>ターミナル内のプログラムが管理者権限を要求します。</string>
</dict>
</plist>
PLIST

if [[ "$CONFIG" == "release" ]]; then
  strip -x "$OUT/Contents/MacOS/AITerminal"
fi

codesign --force --sign - "$OUT"
codesign --verify --strict "$OUT"

if [[ "$INSTALL_APPS" -eq 1 ]]; then
  DEST="/Applications/AITerminal.app"
  STAGE="$(mktemp -d /Applications/.AITerminal.XXXXXXXX)"
  cleanup() {
    if [[ -d "$STAGE/old.app" && ! -e "$DEST" ]]; then
      mv "$STAGE/old.app" "$DEST" || return 1
    fi
    rm -rf "$STAGE"
  }
  trap cleanup EXIT
  ditto "$OUT" "$STAGE/AITerminal.app"
  codesign --verify --strict "$STAGE/AITerminal.app"
  if [[ -e "$DEST" ]]; then
    [[ "$(plutil -extract CFBundleIdentifier raw -o - "$DEST/Contents/Info.plist")" == "jp.skillbridge.ai-terminal" ]]
    mv "$DEST" "$STAGE/old.app"
  fi
  mv "$STAGE/AITerminal.app" "$DEST"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$OUT" || true
  rm -rf "$OUT"
  echo "Installed: $DEST"
else
  echo "$OUT"
fi
