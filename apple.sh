#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out=apple
profile=${BURROW_PROFILE:-release}
targets=${CARGO_TARGET_DIR:-target}
export MACOSX_DEPLOYMENT_TARGET=13.0 IPHONEOS_DEPLOYMENT_TARGET=17.0
version=$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)
all="aarch64-apple-darwin:macos aarch64-apple-ios:ios aarch64-apple-ios-sim:ios-sim"
wanted=${APPLE_PLATFORMS:-$(for build in $all; do printf '%s ' "${build##*:}"; done)}
builds=""
for platform in $wanted; do
  match=""
  for build in $all; do [ "${build##*:}" = "$platform" ] && match=$build; done
  [ -n "$match" ] || { echo "APPLE_PLATFORMS: unknown platform $platform (one of: macos ios ios-sim)" >&2; exit 1; }
  builds="$builds $match"
done
first=$(set -- $builds; echo "${1%%:*}")
for build in $builds; do
  rustup target add "${build%%:*}" >/dev/null
  cargo build --locked --profile "$profile" --lib --target "${build%%:*}"
done
rm -rf "$out/BurrowFFI.xcframework" "$out/Sources/BurrowKit/burrow.swift" "$out/build"
cargo run --locked --features bindgen --bin uniffi-bindgen -- generate \
  --library "$targets/$first/$profile/libburrow.dylib" --language swift --out-dir "$out/build/bindings"
mkdir -p "$out/Sources/BurrowKit"
mv "$out/build/bindings/BurrowKit.swift" "$out/Sources/BurrowKit/burrow.swift"

plist() {
  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>BurrowFFI</string>
  <key>CFBundleIdentifier</key><string>io.github.lumysia.burrow</string>
  <key>CFBundleName</key><string>BurrowFFI</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>$1</key><string>$2</string>
</dict></plist>
PLIST
}

args=()
for build in $builds; do
  target=${build%%:*} platform=${build##*:}
  fw="$out/build/$platform/BurrowFFI.framework"
  if [ "$platform" = macos ]; then
    root="$fw/Versions/A"
    mkdir -p "$root/Headers" "$root/Modules" "$root/Resources"
    plist LSMinimumSystemVersion "$MACOSX_DEPLOYMENT_TARGET" > "$root/Resources/Info.plist"
    ln -s A "$fw/Versions/Current"
    for link in BurrowFFI Headers Modules Resources; do ln -s "Versions/Current/$link" "$fw/$link"; done
    install=@rpath/BurrowFFI.framework/Versions/A/BurrowFFI
  else
    root="$fw"
    mkdir -p "$root/Headers" "$root/Modules"
    plist MinimumOSVersion "$IPHONEOS_DEPLOYMENT_TARGET" > "$root/Info.plist"
    install=@rpath/BurrowFFI.framework/BurrowFFI
  fi
  cp "$targets/$target/$profile/libburrow.dylib" "$root/BurrowFFI"
  install_name_tool -id "$install" "$root/BurrowFFI"
  cp "$out/build/bindings/BurrowFFI.h" "$root/Headers/"
  printf 'framework module BurrowFFI {\n    umbrella header "BurrowFFI.h"\n    export *\n}\n' > "$root/Modules/module.modulemap"
  args+=(-framework "$fw")
done
xcodebuild -create-xcframework "${args[@]}" -output "$out/BurrowFFI.xcframework" >/dev/null
rm -rf "$out/build"
