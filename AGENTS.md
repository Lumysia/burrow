# AGENTS.md

Burrow is a friends circle with no servers: a Rust library (`burrow`) with a Swift package on top (`BurrowKit`, generated with UniFFI). Apps are built on it elsewhere; this repository is the library, its bindings and its docs.

## Layout

- `src/`: the crate. `groups/` (groups on the vendored crates), `identity.rs` (people, devices, device lists), `session.rs` (the handshake and sealed traffic), `node.rs` (a device online), `messages.rs`, `records.rs` and `mailbox.rs` (DHT records), `room/` (rooms), and `ffi/`, the only place the Swift API is defined.
- `crates/burrow-suite`: the cipher suites. `vendor/`: p2panda-auth and p2panda-encryption, changed as each `UPSTREAM.md` lists; formatted with rustfmt's defaults.
- `tests/`: integration tests; `tests/vectors/`: test vectors, which must keep passing in every release.
- `apple/`: the Swift package and its tests: `BurrowKit` (the generated bindings) and `BurrowModel` (observable state for apps, on BurrowKit only, no app's taste in it). `apple.sh` builds the xcframework and the bindings into it; `BURROW_PROFILE=ci` builds the same code faster and bigger, for tests; `APPLE_PLATFORMS` (e.g. `"macos ios"`) builds only those slices, all three (`macos ios ios-sim`) when unset. It needs macOS with Xcode and rustup; the devcontainer covers the Rust side only.
- `docs/design.md`: the plan and the decisions behind it. `docs/protocol.md`: the wire format. `docs/api.md`: Swift API contracts the signatures don't show. `docs/model.md`: what BurrowModel does that its names don't say. `docs/cli.md`: the `burrow` command beyond `usage.txt`. `docs/queue.md`: known gaps. `CHANGELOG.md`: every change apps must know about.
- Docs stay short: what the code says clearly gets no doc, or a pointer to the file. Tables over prose, each fact once.

## Checks

- `cargo fmt --check`, `cargo clippy --locked --all-targets -- -D warnings`, `cargo test --locked`.
- On a Mac: `./apple.sh && swift test --package-path apple`.
- CI runs the cargo job when Rust code or the build files change and the Apple job when the FFI, the Swift package or the build files change; Markdown-only changes run nothing.

## Design rules

- The Swift API is what apps depend on: every change to it adds one line to `CHANGELOG.md` in the same pull request, breaking ones marked **Breaking** with what to do, because apps pin a release and upgrade from the changelog. `docs/api.md` changes only where a contract (ordering, durability, limits, what throws) changes.
- A wire format change updates `docs/protocol.md` in the same pull request where a wire fact changes, so another implementation can follow it, and says in the pull request whether it bumps the wire version: `WIRE` in `src/session.rs` goes up by one for any change an older app cannot follow (a new message kind it would need, a changed body or record); `OLDEST_WIRE` goes up when this app stops speaking an older version. A change older apps skip harmlessly does not bump. Apps show "needs an update" from these, so a missed bump leaves a dead button.
- Cryptography comes from maintained crates only, behind a suite (`crates/burrow-suite`); no primitive is written here. New suites come with test vectors. Suites are what let an algorithm be replaced without breaking old data.
- Trust never rests on one classical algorithm: what is signed is signed with both halves of a hybrid key, and what is secret is keyed through the hybrid KEM. Ed25519 ids from iroh and the DHT are addresses only.
- Nothing about a person is readable by someone they did not let in: DHT records are sealed and published under keys only friends can derive.
- Code that runs during a connection must fit a 512 KiB stack (iOS secondary threads): box large keys rather than keeping them by value in futures.
- Untrusted bytes are decoded strictly (no trailing bytes) and sizes are checked before work is done for an unauthenticated peer.
- Group entries need the signer's Devices op first; load only bundles, never people lists, before applying a local op.

## Working on the project

- Examples, fixtures, tests and docs use made-up data only: nothing from a real person's notes, messages, queries or life.
- Everything in the repo (code, docs, commits) is English.
- Ordinary implementation choices are yours: decide, write the choice and its one-line reason in `docs/design.md` (replacing any line it supersedes), and mention it in your report. Product decisions (what people get, direction, scope) belong to the maintainers; ask about those.
- If a requested approach looks weaker than an alternative, say so with the reason before building it.
- Report each state separately: implemented, tested (which checks, which real run), committed, pushed, CI. Say plainly what was not verified.
- Commit on a branch as you go. Merge to `main`, tag, release or publish only when the task asks for it.
- Work only in this checkout, on the current branch. Temporary files go under `target/` or a git-ignored path and are removed when done.

## Delegating to subagents

Do the work yourself by default: design, code, fixes and review. A subagent starts cold and hands back a summary you must check, so it usually costs more than it saves. Hand off only simple work that would burn your context for little (a mechanical sweep over many files, a long log to search), to a smaller model that fits the job.

- A brief says what and why, not how: the goal, the decisions that apply, the non-obvious constraints, which files it owns, the checks that decide "done", and a progress file to update after each step.
- Parallel subagents only on disjoint files. Each shared helper has one owner.
- A subagent's summary is a claim. Read its diff and rerun the checks before building on it.
- A reviewer is at least as strong as the writer and marks each finding *likely* (ordinary use: data loss, crash, wrong result) or *rare* (hostile input, odd timing, limits nobody reaches). Fix the likely ones with a regression test; put rare ones in `docs/queue.md` unless the fix is cheap and local. Security findings in the handshake, keys or records count as likely.

## Long work

- Any run can be cut off. For work longer than a few steps, keep `docs/progress/<task>.md`: the goal, what is done, decisions, what is next, updated after each step, ending with `## Final`. When the work merges, move what lasts into `docs/design.md` and `docs/queue.md` and delete the file.
- Finish the whole goal in one run. Don't end your turn to wait for something while work remains you can do.
- Leftovers and known bugs go into `docs/queue.md` the moment you find them, not into a promise in your report.

## Before building

- Before writing any non-trivial component, look for maintained libraries and better approaches. Check the licence (MIT/Apache/BSD/CC0 to ship; GPL, non-commercial and unlicensed work only as ideas), upkeep, and that it runs on our versions. Adopt, adapt or write our own, and record why in `docs/design.md`.
- Take versions of Rust, crates, actions and tools from current official sources, not memory.

## Code

- No backward compatibility while there are no users of a release: when a format or name changes, change it everywhere and delete the old one. After a release, the changelog says what breaks.
- No comments in code. Names and structure explain it; keep one only when the code cannot be understood without it, or a file header must carry it (licence, tool directive, shebang). This includes `///` and `//!` doc comments: contracts the code can't show live in `docs/`. Never add a comment that restates a line, narrates a change or describes the setup.
- Few general mechanisms, no special cases. No matching on error text or hostnames. Define each list, limit or constant once and derive variants from it.
- When a test needs an outside service (relay, proxy, Nostr, mDNS), run a real local one (iroh-relay server, fast-socks5, nostr-sdk LocalRelay, a raw listener) and check the test fails with the feature switched off.
- Reproduce a bug before fixing it; if two fixes built on one assumption fail, the assumption is the bug. If a test can't pass, say why; never loosen or move an assertion to make it green.
- CI is where the full suites run. Locally, run what you need while writing. Push the branch and open the pull request when the first sizeable part compiles; a newer push cancels the older run. Don't sit watching a run. Write each check once, at the cheapest level that can see it, and extend an existing test before adding one that repeats its setup.
- Split a file by responsibility before it grows past about 500 lines (generated code and static data excepted).
- No dead code, commented-out code or bare `TODO`. No secrets in the repo.

## Git

- Conventional Commits, one-line subjects, a body only when the why isn't obvious. The repo's local author identity is set on purpose; commits use it as configured.
- Pull request titles are Conventional Commit subjects (`feat: ...`, `fix(session): ...`), because a squash merge makes the title the commit on `main`; CI checks it (`.github/workflows/pr-title.yml`).
- Squash merges. Whoever merges a branch deletes it, local and remote, in the same step (`gh pr merge --squash --delete-branch`) and runs `git fetch --prune`.
- In GitHub Actions, reference well-known actions by major tag (`@v7`), not by commit SHA.
- Releases: move the `Unreleased` part of `CHANGELOG.md` under the new version's heading, bump the version in `Cargo.toml`, squash-merge with a subject like `feat: <summary> (vX.Y.Z)`, and once CI is green on that commit push the tag `vX.Y.Z`. Versions follow semver from the commit types since the last tag: below 1.0, a feature or a breaking change is a minor bump and `fix`/`perf` a patch. The tag's check (`.github/workflows/release-check.yml`) fails a bump that is too small; run `.github/scripts/release-bump-check.py <version>` before tagging.
