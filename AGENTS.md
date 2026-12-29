# AGENTS.md

Burrow is a friends circle with no servers, as a Swift package: people with several devices, friends, groups, messages, moments, presence and rooms, all peer to peer and end to end encrypted. Apps use it through one public API; it knows nothing about any app. This repository is the package, the small Rust network shim under it, and their docs. The Rust implementation that came before is on the `rust` branch (last release `v0.51.4`, tag `rust-final`).

## Layout

One Swift package (`Package.swift` at the root). Each work package is one module with its own folder under `Sources/` and its own tests under `Tests/`; each has one owner, and other modules only use what it offers.

| Module | Owner | What it holds |
|---|---|---|
| `BurrowCore` | B1 | Identifiers and hybrid time, the cipher suite (`Suite/`), the wire codec, the store and secrets, the network interface, the public API (`API/`): area protocols, value types, events, app data kinds, and the read models (`ReadModels/`) with their display rules |
| `BurrowFake` | B1 | An in-memory implementation of the whole public API with simulation controls, for app UI work, previews and tests |
| `BurrowTestSupport` | B1 | An in-memory network and temporary folders for other modules' tests (not a product) |
| `BurrowTestWorld` | B5 | A multi-device world of people, friends and a channel router that later modules' tests plug into (not a product) |
| `BurrowVoice`, `COpus` | B7 | The sound of voice: Opus from source, the jitter buffer, mixing |
| `BurrowNetwork` | B2 | Connections, handshake, channels, boards, proxy, network check, the test network, the headless Linux device; builds `shim/` |
| `BurrowSync` | B3 | The data registry, logs, records, sender keys, merge rules, catching up, the carrier interface |
| `BurrowPeople`, `BurrowFriends`, `BurrowChats`, `BurrowLive`, `BurrowCarriers` | B4–B8 | People and devices; friends; conversations, groups, moments and files; presence, channels and rooms; offline carriers |

- `shim/`: the Rust network shim (iroh, Mainline DHT, Nostr, mail), owned by B2. It only moves bytes: everything that knows about people, friends or messages is Swift.
- Read models are concrete classes in `BurrowCore` whose display rules live there once; engines (the fake now, the real modules later) only push rows into them. B4 owns `DeviceList`'s rules, B5 `FriendDirectory`'s, B6 `ChatList`'s, `ConversationView`'s and `MomentFeed`'s, B3 `HistoryStatus`'s.
- Foundation types other modules need but apps must not see are `package` access; what apps use is `public`.
- `docs/design.md`: decisions and why. `docs/protocol.md`: wire facts another implementation needs. `docs/api.md`: contracts the signatures don't show. `docs/media.md`: the design of calls and game sharing. `docs/queue.md`: known gaps. `CHANGELOG.md`: every change apps must know about.
- Docs stay short: what the code says clearly gets no doc, or a pointer to the file. Tables over prose, each fact once.

## Checks

- `swift build` and `swift test` on Linux (Swift 6.4, `libsqlite3-dev`; 6.2.1 is too old for swift-crypto 5) and on macOS 26 with Xcode 26. macOS CI builds with Swift 6.3, which rejects some code 6.4 accepts (captures, and a closure calling a method that has the same name as a variable outside the closure), so build once with 6.3.3 before pushing concurrency changes.
- Tests that measure the process's memory (`BURROW_ALONE`) are skipped in a plain `swift test`, because the tests running beside them count too; run them alone with `BURROW_ALONE=1 swift test --filter <name>` (macOS CI does).
- `.github/scripts/check-wire-schema.sh` checks the wire fixtures against `docs/wire.cddl`; the fuzzer builds with `swift build -c release --product BurrowFuzz -Xswiftc -sanitize=fuzzer,address -Xswiftc -DFUZZING` (Linux).
- CI runs all of these, plus an iOS build (`xcodebuild build -scheme Burrow-Package -destination 'generic/platform=iOS Simulator'`); Markdown-only changes run nothing. One run covers one tree: merging cancels the pull request's run and `main` skips what a green one passed.

## Design rules

- The public API is what apps depend on: every change to it adds one line to `CHANGELOG.md` in the same pull request, breaking ones marked **Breaking** with what to do. The owner of an interface changes it and every caller in one go, and says so on the team's board.
- Every kind of synced data, Burrow's own included, is registered once (`KindDescriptor`): name, category, readers, merge rule, size limit, retention. Nothing gets its own sync path. Merge rules are the fixed list in `MergeRule`; apps never bring their own.
- A new or changed wire object gets its rule in `docs/wire.cddl`, a fixture in `Tests/BurrowCoreTests/Vectors/wire/` and a line in `WireSchemaTests` and the fuzz target. A wire change updates `docs/protocol.md` in the same pull request, and an incompatible one bumps the protocol version, so apps can say "needs an update" instead of failing.
- Cryptography comes only from CryptoKit (swift-crypto on Linux), composed in `Suite/`; no other module calls an algorithm directly and no primitive is written here. Every purpose label is in `Suite/Purposes.swift`; a module that needs one asks B1. New suites come with test vectors, and the vectors in `Tests/BurrowCoreTests/Vectors` must keep passing in every release.
- Trust never rests on one classical algorithm: what is signed is signed with both halves of a hybrid key (ML-DSA-65 and Ed25519), and what is secret is keyed through X-Wing.
- Signatures cover the exact bytes that travel; nothing is re-encoded before verifying.
- Untrusted bytes are decoded strictly (`Wire.decode`: size limit first, one item at most 64 deep, the deterministic encoding only, integers checked against their field). Nothing traps on input from outside.
- No migrations before a release has users: each module declares its tables as a `Schema`. A kept schema that differs fails the store with `StoreError.differentSchema` instead of being changed or reset; a derived one (a projection of the log, `derived: true`) is dropped and replayed from the log on open. Data that isn't in the log or in records is never derived.

## Working on the project

- Examples, fixtures, tests and docs use made-up data only: nothing from a real person's notes, messages, queries or life.
- Everything in the repo (code, docs, commits) is English.
- Ordinary implementation choices are yours: decide, write the choice and its one-line reason in `docs/design.md` (replacing any line it supersedes), and mention it in your report. Product decisions (what people get, direction, scope) belong to the maintainers; ask about those.
- If a requested approach looks weaker than an alternative, say so with the reason before building it.
- Report each state separately: implemented, tested (which checks, which real run), committed, pushed, CI. Say plainly what was not verified.
- Commit on a branch as you go. Merge to `main`, tag, release or publish only when the task asks for it.
- Keep moving: never wait for CI, a build or a review to finish. Run quick local checks for what you changed, push, and go on to the next piece; a red CI run is fixed in the next push.
- Temporary files go under `.build/` or a git-ignored path and are removed when done.

## Delegating to subagents

Do the work yourself by default: design, code, fixes and review. A subagent starts cold and hands back a summary you must check, so it usually costs more than it saves. Hand off only simple work that would burn your context for little (a mechanical sweep over many files, a long log to search), to a smaller model that fits the job.

- A brief says what and why, not how: the goal, the decisions that apply, the non-obvious constraints, which files it owns, the checks that decide "done", and a progress file to update after each step.
- Parallel subagents only on disjoint files. Each shared helper has one owner.
- A subagent's summary is a claim. Read its diff and rerun the checks before building on it.
- A reviewer is at least as strong as the writer and marks each finding *likely* (ordinary use: data loss, crash, wrong result) or *rare* (hostile input, odd timing, limits nobody reaches). Fix the likely ones with a regression test; put rare ones in `docs/queue.md` unless the fix is cheap and local. Security findings in the handshake, keys or records count as likely.

## Long work

- Any run can be cut off. For work longer than a few steps, keep a progress file: the goal, what is done, decisions, what is next, updated after each step. When the work merges, move what lasts into `docs/design.md` and `docs/queue.md`.
- Finish the whole goal in one run. Don't end your turn to wait for something while work remains you can do.
- Leftovers and known bugs go into `docs/queue.md` the moment you find them, not into a promise in your report.

## Before building

- Before writing any non-trivial component, look for maintained libraries and better approaches. Check the licence (MIT/Apache/BSD/CC0 to ship; GPL, non-commercial and unlicensed work only as ideas), upkeep, and that it runs on our versions and on Linux. Adopt, adapt or write our own, and record why in `docs/design.md`.
- Take versions of Swift, packages, crates, actions and tools from current official sources, not memory.

## Code

- No backward compatibility while there are no users of a release: when a format or name changes, change it everywhere and delete the old one. After a release, the changelog says what breaks.
- No comments in code. Names and structure explain it; keep one only when the code cannot be understood without one, or a file header must carry it (licence, tool directive). This includes `///` doc comments: contracts the code can't show live in `docs/api.md`.
- Few general mechanisms, no special cases. No matching on error text or hostnames. Define each list, limit or constant once and derive variants from it.
- Swift 6 language mode, strict concurrency. Read models are `@MainActor`; everything crossing modules is `Sendable`. Public and package errors are typed (`throws(BurrowError)`).
- A regression test counts once it has failed on the old code. A test of a sender being cut off past a limit waits for the disconnect before it reads, or on a busy machine the reader keeps up and it fails for nothing.
- In `BurrowTestWorld` nobody dials again on their own, and `person(named:)` introduces everyone to everyone. A test of what sync carries uses `World(meets: false)`, `meet` for exactly the people who should know each other, and `catchUp()`.
- When a test needs an outside service (relay, proxy, Nostr, mail), run a real local one and check the test fails with the feature switched off.
- Reproduce a bug before fixing it; if two fixes built on one assumption fail, the assumption is the bug. If a test can't pass, say why; never loosen or move an assertion to make it green.
- CI is where the full suites run. Push the branch and open the pull request when the first sizeable part compiles; don't sit watching a run. Write each check once, at the cheapest level that can see it, and extend an existing test before adding one that repeats its setup.
- Split a file by responsibility before it grows past about 500 lines (generated code and static data excepted).
- No dead code, commented-out code or bare `TODO`. No secrets in the repo.

## Git

- Conventional Commits, one-line subjects, a body only when the why isn't obvious. The repo's local author identity is set on purpose; commits use it as configured.
- Pull request titles are Conventional Commit subjects (`feat: ...`, `fix(sync): ...`), because a squash merge makes the title the commit on `main`; CI checks it (`.github/workflows/pr-title.yml`).
- Squash merges. Whoever merges a branch deletes it, local and remote, in the same step (`gh pr merge --squash --delete-branch`) and runs `git fetch --prune`.
- In GitHub Actions, reference well-known actions by major tag (`@v7`), not by commit SHA.
- Releases: move the `Unreleased` part of `CHANGELOG.md` under the new version's heading, squash-merge with a subject like `feat: <summary> (vX.Y.Z)`, and once CI is green on that commit push the tag `vX.Y.Z` (Swift Package Manager reads versions from tags). Versions follow semver from the commit types since the last tag: below 1.0, a feature or a breaking change is a minor bump and `fix`/`perf` a patch. The tag's check (`.github/workflows/release-check.yml`) fails a bump that is too small; run `.github/scripts/release-bump-check.py <version>` before tagging.
