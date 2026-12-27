#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

usage() {
  echo "usage: shim/build.sh linux [--zip] | windows [--zip] | apple [--zip] [triple...]" >&2
  echo "  linux: BurrowShimFFI.artifactbundle for this machine's triple" >&2
  echo "  windows: BurrowShimFFI.artifactbundle for x86_64 Windows (run from Git Bash)" >&2
  echo "  apple: BurrowShimFFI.xcframework for the given Apple triples (default: every macOS, iOS and simulator triple)" >&2
  exit 2
}

[ $# -ge 1 ] || usage
kind=$1
shift
zip=
if [ "${1:-}" = --zip ]; then zip=--zip; shift; fi
profile=release
targets=${CARGO_TARGET_DIR:-target}
out=build
name=BurrowShimFFI
version=$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)
export MACOSX_DEPLOYMENT_TARGET=26.0 IPHONEOS_DEPLOYMENT_TARGET=26.0

library() {
  case $1 in
    *-windows-msvc) echo "$targets/$1/$profile/burrow_bundle.lib" ;;
    *) echo "$targets/$1/$profile/libburrow_bundle.a" ;;
  esac
}

compile() {
  rustup target add "$1" >/dev/null
  cargo build --locked --profile "$profile" --package burrow-bundle --lib --target "$1"
}

bindings() {
  rm -rf "$out/bindings"
  cargo run --locked --package burrow-bundle --features bindgen --bin uniffi-bindgen -- generate \
    --library "$(library "$1")" --language swift --out-dir "$out/bindings" --no-format
  rm -rf "$out/headers"
  mkdir -p "$out/headers"
  for module in BurrowShim BurrowTestShim; do
    mkdir -p "../Sources/$module"
    cp "$out/bindings/$module.swift" "../Sources/$module/$module.swift"
    cp "$out/bindings/${module}FFI.h" "$out/headers/"
    cat "$out/bindings/${module}FFI.modulemap" >> "$out/headers/module.modulemap"
  done
}

package_zip() {
  [ "$zip" = --zip ] || return 0
  (cd "$out" && rm -f "$1.zip" && if command -v zip >/dev/null; then zip -qry "$1.zip" "$1"; else 7z a -tzip -bso0 "$1.zip" "$1"; fi)
  echo "$out/$1.zip"
}

artifactbundle() {
  local triple=$1 swift_triple=$2 file=$3 bundle
  compile "$triple"
  bindings "$triple"
  bundle="$out/$name.artifactbundle"
  rm -rf "$bundle"
  mkdir -p "$bundle/$triple" "$bundle/include"
  cp "$(library "$triple")" "$bundle/$triple/$file"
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
          "path": "$triple/$file",
          "supportedTriples": ["$swift_triple"],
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

linux() {
  local triple
  triple=$(rustc -vV | sed -n 's/^host: //p')
  artifactbundle "$triple" "$triple" libburrow_shim.a
}

windows() {
  export AWS_LC_SYS_PREBUILT_NASM=1
  artifactbundle x86_64-pc-windows-msvc x86_64-unknown-windows-msvc burrow_shim.lib
}

apple() {
  local triples=("$@")
  [ ${#triples[@]} -gt 0 ] || triples=(aarch64-apple-darwin x86_64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios)
  for triple in "${triples[@]}"; do compile "$triple"; done
  bindings "${triples[0]}"
  local args=() platform
  for platform in apple-darwin apple-ios apple-ios-sim; do
    local libraries=()
    for triple in "${triples[@]}"; do
      case $triple in
        *-apple-ios-sim | x86_64-apple-ios) [ $platform = apple-ios-sim ] && libraries+=("$(library "$triple")") ;;
        *-apple-ios) [ $platform = apple-ios ] && libraries+=("$(library "$triple")") ;;
        *-apple-darwin) [ $platform = apple-darwin ] && libraries+=("$(library "$triple")") ;;
        *) echo "not an Apple triple: $triple" >&2; exit 2 ;;
      esac
    done
    [ ${#libraries[@]} -gt 0 ] || continue
    mkdir -p "$out/$platform"
    lipo -create "${libraries[@]}" -output "$out/$platform/libburrow_shim.a"
    args+=(-library "$out/$platform/libburrow_shim.a" -headers "$out/headers")
  done
  rm -rf "$out/$name.xcframework"
  xcodebuild -create-xcframework "${args[@]}" -output "$out/$name.xcframework" >/dev/null
  package_zip "$name.xcframework"
}

case $kind in
  linux) linux ;;
  windows) windows ;;
  apple) apple "$@" ;;
  *) usage ;;
esac
