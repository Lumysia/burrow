#!/bin/sh
set -eu
version=1.29.4
target=$(uname -m)-unknown-linux-gnu
case $target in
    x86_64-*) sum=dd881cd289f588cae10e098b675fe77e2dc66cba7246a2ef2381f33a0f363c13 ;;
    aarch64-*) sum=62688ed6e38d7331725d3d7d6029811188350be85d74f07f6edf22929a8a9125 ;;
    *) echo "no rustup checksum for $target"; exit 1 ;;
esac
tool=$(mktemp -d)
trap 'rm -rf "$tool"' EXIT
curl --proto '=https' -sSfL -o "$tool/rustup-init" "https://static.rust-lang.org/rustup/archive/$version/$target/rustup-init"
echo "$sum  $tool/rustup-init" | sha256sum -c -
chmod +x "$tool/rustup-init"
"$tool/rustup-init" -y --profile minimal --default-toolchain none
