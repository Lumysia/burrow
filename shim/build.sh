#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

usage() {
  echo "usage: shim/build.sh linux|apple [--zip]" >&2
  echo "  linux: BurrowShimFFI.artifactbundle for this machine's triple" >&2
  echo "  apple: BurrowShimFFI.xcframework for macOS, iOS and the iOS simulator" >&2
  echo "  BURROW_SHIM_PROFILE: cargo profile (default ci; releases use release)" >&2
  exit 2
}

[ $# -ge 1 ] || usage
kind=$1
zip=${2:-}
profile=${BURROW_SHIM_PROFILE:-ci}
targets=${CARGO_TARGET_DIR:-target}
out=build
name=BurrowShimFFI
version=$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)
export MACOSX_DEPLOYMENT_TARGET=26.0 IPHONEOS_DEPLOYMENT_TARGET=26.0

library() {
  echo "$targets/$1/$profile/libburrow_shim.a"
}

compile() {
  rustup target add "$1" >/dev/null
  cargo build --locked --profile "$profile" --lib --target "$1"
}

bindings() {
  rm -rf "$out/bindings"
  cargo run --locked --features bindgen --bin uniffi-bindgen -- generate \
    --library "$(library "$1")" --language swift --out-dir "$out/bindings" --no-format
  mkdir -p ../Sources/BurrowShim
  cp "$out/bindings/BurrowShim.swift" ../Sources/BurrowShim/BurrowShim.swift
  mkdir -p "$out/headers"
  cp "$out/bindings/$name.h" "$out/headers/$name.h"
  cp "$out/bindings/$name.modulemap" "$out/headers/module.modulemap"
}

package_zip() {
  [ "$zip" = --zip ] || return 0
  (cd "$out" && rm -f "$1.zip" && zip -qry "$1.zip" "$1")
  echo "$out/$1.zip"
}

linux() {
  local triple bundle
  triple=$(rustc -vV | sed -n 's/^host: //p')
  compile "$triple"
  bindings "$triple"
  bundle="$out/$name.artifactbundle"
  rm -rf "$bundle"
  mkdir -p "$bundle/$triple" "$bundle/include"
  cp "$(library "$triple")" "$bundle/$triple/libburrow_shim.a"
  cp "$out/headers/"* "$bundle/include/"
  cat > "$bundle/info.json" <<JSON
{
  "schemaVersion": "1.0",
  "artifacts": {
    "$name": {
      "type": "staticLibrary",
      "version": "$version",
      "variants": [
        {
          "path": "$triple/libburrow_shim.a",
          "supportedTriples": ["$triple"],
          "staticLibraryMetadata": {
            "headerPaths": ["include"],
            "moduleMapPath": "include/module.modulemap"
          }
        }
      ]
    }
  }
}
JSON
  package_zip "$name.artifactbundle"
}

apple() {
  local slices=(aarch64-apple-darwin x86_64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios)
  for triple in "${slices[@]}"; do compile "$triple"; done
  bindings aarch64-apple-darwin
  mkdir -p "$out/macos" "$out/ios-sim"
  lipo -create "$(library aarch64-apple-darwin)" "$(library x86_64-apple-darwin)" -output "$out/macos/libburrow_shim.a"
  lipo -create "$(library aarch64-apple-ios-sim)" "$(library x86_64-apple-ios)" -output "$out/ios-sim/libburrow_shim.a"
  rm -rf "$out/$name.xcframework"
  xcodebuild -create-xcframework \
    -library "$out/macos/libburrow_shim.a" -headers "$out/headers" \
    -library "$(library aarch64-apple-ios)" -headers "$out/headers" \
    -library "$out/ios-sim/libburrow_shim.a" -headers "$out/headers" \
    -output "$out/$name.xcframework" >/dev/null
  package_zip "$name.xcframework"
}

case $kind in
  linux) linux ;;
  apple) apple ;;
  *) usage ;;
esac
