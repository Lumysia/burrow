# Changelog

Every release is a git tag. One line per change; **Breaking** says what to do. Entries for the Rust releases up to 0.51.4 are on the [`rust`](https://github.com/Lumysia/burrow/blob/rust/CHANGELOG.md) branch.

## Unreleased

- **Breaking** Burrow is a Swift package now: depend on `BurrowCore` (and `BurrowFake` for previews and tests) from this repository's root instead of `BurrowKit` and `BurrowModel` under `apple/`. It doesn't talk to the Rust releases; accounts move over with a one-time conversion that keeps each recovery phrase.
