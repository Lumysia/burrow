# Network shim

The small Rust library under Burrow's network module: iroh endpoints, Mainline DHT, Nostr and pkarr reads and writes, mail in and out, and proxies. It only moves bytes; everything that knows about people, friends or messages is Swift. Owned by the network work package (`BurrowNetwork`), built and linked from there.
