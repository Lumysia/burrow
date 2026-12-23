# Network shim

The small Rust library under Burrow's network module (`BurrowNetwork`): iroh endpoints and connections, the Mainline DHT, Nostr and pkarr boards, mail (chatmail accounts, PGP/MIME, SMTP and IMAP) and the proxy bridge. It only moves bytes; everything that knows about people, friends or messages is Swift.

- `shim/build.sh linux` builds `build/BurrowShimFFI.artifactbundle` for this machine; `shim/build.sh apple [triple...]` builds `build/BurrowShimFFI.xcframework`. Both regenerate `Sources/BurrowShim/BurrowShim.swift` and `Sources/BurrowTestShim/BurrowTestShim.swift` through UniFFI. Use them with `BURROW_SHIM=source swift build`.
- `testnet/` is the local relay, boards, proxy and mail server our tests run, behind their own Swift module. `bundle/` puts both crates into the one static library; an app never names `BurrowTestShim`, so the linker leaves that part out.
- Releases, pinning and why: `docs/design.md`, "Network".
