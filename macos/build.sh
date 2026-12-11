#!/usr/bin/env bash
set -euo pipefail

macos_dir="$(cd "$(dirname "$0")" && pwd)"
repo_dir="$(dirname "$macos_dir")"
case "${1:-}" in
  '') architectures=(arm64 x86_64) ;;
  --native) architectures=("$(uname -m)") ;;
  *) echo "Usage: bash macos/build.sh [--native]" >&2; exit 2 ;;
esac

scratch="$(mktemp -d "${TMPDIR:-/tmp}/futures-basis-macos.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
bundle="$scratch/期货贴水看板.app"
contents="$bundle/Contents"
resources="$contents/Resources"
executable="$contents/MacOS/FuturesBasisWidget"
mkdir -p "$contents/MacOS" "$resources/market"

cp "$macos_dir/Info.plist" "$contents/Info.plist"
for module in calendar engine sources; do
  cp "$repo_dir/wechat/miniprogram/lib/$module.js" "$resources/market/"
done

sips -s format icns "$repo_dir/src/app.ico" --out "$resources/AppIcon.icns" >/dev/null

binaries=()
for architecture in "${architectures[@]}"; do
  binary="$scratch/FuturesBasisWidget-$architecture"
  xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -O -whole-module-optimization \
    -module-cache-path "$scratch/cache-$architecture" -target "$architecture-apple-macosx12.0" \
    "$macos_dir"/Sources/*.swift -o "$binary"
  binaries+=("$binary")
done

if ((${#binaries[@]} == 1)); then
  mv "${binaries[0]}" "$executable"
else
  xcrun lipo -create "${binaries[@]}" -output "$executable"
fi
codesign --force --sign - --timestamp=none "$bundle"
codesign --verify --strict "$bundle"

output="$repo_dir/dist/期货贴水看板.app"
mkdir -p "$repo_dir/dist"
rm -rf "$output"
mv "$bundle" "$output"
printf '%s\n' "$output"
