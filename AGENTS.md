# AGENTS.md

Burrow is a friends circle with no servers: a Rust library (`burrow`) with a Swift package on top (`BurrowKit`, generated with UniFFI). Apps are built on it elsewhere; this repository is the library, its bindings and its docs.

## Layout

- `src/`: the crate. `suite.rs` (cipher suites), `identity.rs` (people, devices, device lists), `session.rs` (the handshake and sealed traffic), `node.rs` (a device online), `messages.rs`, `records.rs` and `mailbox.rs` (DHT records), rooms, and `ffi.rs`, the only place the Swift API is defined.
- `tests/`: integration tests; `tests/vectors/`: test vectors, which must keep passing in every release.
- `apple/`: the Swift package and its tests. `apple.sh` builds the xcframework and the bindings into it (macOS with Xcode and rustup); `BURROW_PROFILE=ci` builds the same code faster and bigger, for tests.
- `docs/design.md`: the plan and the decisions behind it. `docs/protocol.md`: the wire format. `docs/api.md`: the Swift API. `CHANGELOG.md`: every change apps must know about, breaking ones marked.

## Checks

- `cargo fmt`, `cargo clippy --all-targets`, `cargo test`.
- `./apple.sh && swift test --package-path apple` on a Mac.

## Rules for this project

- The Swift API is what apps depend on: every change to it updates `docs/api.md` and `CHANGELOG.md` in the same pull request, breaking ones marked **Breaking** with what to do.
- A wire format change updates `docs/protocol.md` in the same pull request.
- Cryptography comes from audited crates only, behind a suite (`src/suite.rs`); no primitive is written here. New suites come with test vectors.
- Code that runs during a connection must fit a 512 KiB stack (iOS secondary threads): box large keys rather than keeping them by value in futures.

## Working on the project

- Examples, fixtures, tests and docs use made-up data only.
- Everything in the repo (code, docs, commits) is English.
- Ordinary implementation choices are yours: record the choice and its one-line reason in `docs/design.md` and mention it in your report. Product decisions (what people get, direction, scope) belong to the maintainers; ask about those.
- If a requested approach looks weaker than an alternative, say so with the reason before building it.
- Report each state separately: implemented, tested (which checks, which real run), committed, pushed, CI. Say plainly what was not verified.
- Before writing any non-trivial component, look for maintained libraries and better approaches. Check the licence (MIT/Apache/BSD/CC0 to ship; GPL and unlicensed work only as ideas), upkeep, and that it runs on our versions.
- Leftovers and known bugs go into `docs/queue.md` the moment you find them.

## Code

- No comments in code. Names and structure explain it; keep one only when the code cannot be understood without it, or a file header must carry it (licence, tool directive, shebang). This includes `///` and `//!` doc comments: API documentation lives in `docs/`. Never add a comment that restates a line, narrates a change or describes the setup.
- Few general mechanisms, no special cases. Define each list, limit or constant once and derive variants from it.
- Reproduce a bug before fixing it. If a test can't pass, say why; never loosen or move an assertion to make it green.
- Split a file by responsibility before it grows past about 500 lines (generated code and static data excepted).
- No dead code, commented-out code or bare `TODO`.

## Git

- Conventional Commits, one-line subjects; pull request titles are Conventional Commit subjects, since a squash merge makes the title the commit on `main`.
- Squash merges. Whoever merges a branch deletes it.
- In GitHub Actions, reference well-known actions by major tag (`@v4`), not by commit SHA.
- Releases: move the `Unreleased` part of `CHANGELOG.md` under the new version's heading, bump the version in `Cargo.toml`, merge, and tag `vX.Y.Z` on that commit. Below 1.0, a breaking change or a feature is a minor bump and a fix a patch.
