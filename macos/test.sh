#!/usr/bin/env bash
set -euo pipefail

macos_dir="$(cd "$(dirname "$0")" && pwd)"
modules_dir="$(dirname "$macos_dir")/wechat/miniprogram/lib"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/futures-basis-tests.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -module-cache-path "$scratch/cache" \
  "$macos_dir"/Sources/{MarketModels,MarketClient,DockGeometry}.swift \
  "$macos_dir/tests/SmokeTests.swift" -o "$scratch/smoke-tests"
"$scratch/smoke-tests" "$modules_dir"
