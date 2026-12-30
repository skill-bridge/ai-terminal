#!/usr/bin/env bash
# scripts/bootstrap.sh
# Ghostty 描画エンジン (GhosttyKit.xcframework) を固定コミット + ghostty.patch からビルドする。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GHOSTTY_REPO="https://github.com/ghostty-org/ghostty.git"
GHOSTTY_COMMIT="$(tr -d '[:space:]' < "$ROOT/GHOSTTY_COMMIT")"
GHOSTTY_DIR="$ROOT/vendor/ghostty"

ZIG_VERSION="0.17.0"
case "$(uname -m)" in
  arm64)  ZIG_ARCH="aarch64"; ZIG_SHA256="b607e9b9234790a008116ae5bdb71c6243b84b9fb42a53a9e70fde41c06c536a" ;;
  x86_64) ZIG_ARCH="x86_64";  ZIG_SHA256="4f9a1c5269aa17ebda5e6d3c2b89d6cbf36f7d2b22a0306e9ab98f25f95529c6" ;;
  *) echo "error: unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac
ZIG_TARBALL="zig-$ZIG_ARCH-macos-$ZIG_VERSION.tar.xz"
ZIG_URL="https://ziglang.org/download/$ZIG_VERSION/$ZIG_TARBALL"
ZIG_DIR="$ROOT/.tools/zig"
ZIG_FLAGS=(-Demit-xcframework=true -Dxcframework-target=native -Demit-macos-app=false -Doptimize=ReleaseFast)

echo "== AI Terminal bootstrap =="

if ! xcrun -sdk macosx -find metal >/dev/null 2>&1; then
  echo "0. Xcode MetalToolchain を取得中..."
  xcodebuild -downloadComponent MetalToolchain
fi

echo "1. Ghostty ($GHOSTTY_COMMIT) -> vendor/ghostty"
if [[ -d "$GHOSTTY_DIR/.git" ]] && [[ "$(git -C "$GHOSTTY_DIR" rev-parse HEAD 2>/dev/null)" == "$GHOSTTY_COMMIT" ]]; then
  echo "  already at pinned commit"
else
  rm -rf "$GHOSTTY_DIR"
  mkdir -p "$GHOSTTY_DIR"
  git -C "$GHOSTTY_DIR" init -q
  git -C "$GHOSTTY_DIR" remote add origin "$GHOSTTY_REPO"
  git -C "$GHOSTTY_DIR" fetch -q --depth 1 origin "$GHOSTTY_COMMIT"
  git -C "$GHOSTTY_DIR" checkout -q --detach FETCH_HEAD
fi

for patch in ghostty.patch output-stream.patch; do
  if git -C "$GHOSTTY_DIR" apply --reverse --check "$ROOT/scripts/$patch" 2>/dev/null; then
    echo "  $patch: already applied"
  else
    git -C "$GHOSTTY_DIR" apply "$ROOT/scripts/$patch"
    echo "  $patch: applied"
  fi
done

echo "2. Zig $ZIG_VERSION -> .tools/zig"
if [[ -x "$ZIG_DIR/zig" ]] && [[ "$("$ZIG_DIR/zig" version 2>/dev/null)" == "$ZIG_VERSION" ]]; then
  echo "  already present"
else
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  curl -fL --proto '=https' -o "$TMP/$ZIG_TARBALL" "$ZIG_URL"
  echo "$ZIG_SHA256  $TMP/$ZIG_TARBALL" | shasum -a 256 -c - >/dev/null
  rm -rf "$ZIG_DIR"
  mkdir -p "$ZIG_DIR"
  tar -xJf "$TMP/$ZIG_TARBALL" -C "$ZIG_DIR" --strip-components 1
fi

echo "3. Building GhosttyKit.xcframework..."
(cd "$GHOSTTY_DIR" && nice -n 10 "$ZIG_DIR/zig" build "${ZIG_FLAGS[@]}")

mkdir -p "$ROOT/Frameworks"
ln -sfn ../vendor/ghostty/macos/GhosttyKit.xcframework "$ROOT/Frameworks/GhosttyKit.xcframework"
[[ -f "$ROOT/Frameworks/GhosttyKit.xcframework/Info.plist" ]] || {
  echo "error: GhosttyKit.xcframework build missing Info.plist" >&2
  exit 1
}
echo "Done: $ROOT/Frameworks/GhosttyKit.xcframework"
