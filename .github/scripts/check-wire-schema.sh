#!/bin/sh
set -eu
version=0.10.7
sum=08a68f7aae25d5781c82e64f8926ca4cad491bd5d2d2f47c72a848d3ff858b8a
tool=$(mktemp -d)
trap 'rm -rf "$tool"' EXIT
curl -sSfL -o "$tool/cddl.tar.gz" "https://github.com/anweiss/cddl/releases/download/v$version/cddl-linux-amd64.tar.gz"
echo "$sum  $tool/cddl.tar.gz" | sha256sum -c - > /dev/null
tar xzf "$tool/cddl.tar.gz" -C "$tool"
for rule in $(sed -n 's/^\([a-z0-9-]*\) = .*/\1/p' docs/wire.cddl); do
    ls Tests/*/Vectors/wire/"$rule".cbor > /dev/null 2>&1 || { echo "rule $rule in docs/wire.cddl has no fixture"; exit 1; }
done
for fixture in Tests/*/Vectors/wire/*.cbor; do
    rule=$(basename "$fixture" .cbor)
    { echo "root = $rule"; cat docs/wire.cddl; } > "$tool/root.cddl"
    "$tool/cddl-linux-amd64" --ci validate --cddl "$tool/root.cddl" --cbor "$fixture" > /dev/null || { echo "$fixture does not match rule $rule in docs/wire.cddl"; exit 1; }
done
echo "every wire fixture matches docs/wire.cddl"
