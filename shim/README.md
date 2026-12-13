# Network shim

The small Rust library under Burrow's network module (`BurrowNetwork`): iroh endpoints and connections, the Mainline DHT, Nostr and pkarr boards, mail (chatmail accounts, PGP/MIME, SMTP and IMAP) and the proxy bridge, plus the local servers the test network runs. It only moves bytes; everything that knows about people, friends or messages is Swift.

- `shim/build.sh linux` builds `build/BurrowShimFFI.artifactbundle` for this machine; `shim/build.sh apple [triple...]` builds `build/BurrowShimFFI.xcframework`. Both regenerate `Sources/BurrowShim/BurrowShim.swift` through UniFFI. Use them with `BURROW_SHIM=source swift build`.
- Releases, pinning and why: `docs/design.md`, "Network".
