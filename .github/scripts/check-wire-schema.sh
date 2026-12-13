#!/bin/sh
set -eu
version=0.10.7
tool=$(mktemp -d)
trap 'rm -rf "$tool"' EXIT
curl -sSfL "https://github.com/anweiss/cddl/releases/download/v$version/cddl-linux-amd64.tar.gz" | tar xz -C "$tool"
for fixture in Tests/BurrowCoreTests/Vectors/wire/*.cbor; do
    rule=$(basename "$fixture" .cbor)
    { echo "root = $rule"; cat docs/wire.cddl; } > "$tool/root.cddl"
    "$tool/cddl-linux-amd64" --ci validate --cddl "$tool/root.cddl" --cbor "$fixture" > /dev/null || { echo "$fixture does not match rule $rule in docs/wire.cddl"; exit 1; }
done
echo "every wire fixture matches docs/wire.cddl"
