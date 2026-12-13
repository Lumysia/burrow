# Changelog

Every release is a git tag. One line per change; **Breaking** says what to do. Entries for the Rust releases up to 0.51.4 are on the [`rust`](https://github.com/Lumysia/burrow/blob/rust/CHANGELOG.md) branch.

## Unreleased

- **Breaking** Burrow is a Swift package now: depend on `BurrowCore` (and `BurrowFake` for previews and tests) from this repository's root instead of `BurrowKit` and `BurrowModel` under `apple/`. It doesn't talk to the Rust releases; accounts move over with a one-time conversion that keeps each recovery phrase.
- **Breaking** Files added in place and fetch destinations are `FileLocation(root:path:)` under roots the app names in `BurrowConfiguration.fileRoots`, instead of absolute URLs.
- A record kind's merge rule and readers can't change under the same name, even across app updates; `maximumBytes`, message versions and retention can (docs/api.md, App data).
- **Breaking** Record keys and set elements match by Unicode NFC and treat -0.0 as 0.0, and dictionaries with non-string keys (`Int` included) encode as sorted pair arrays.
