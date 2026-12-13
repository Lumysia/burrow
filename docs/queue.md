# Queue

Known gaps, most likely to matter first.

- `KeychainSecrets` has no automated test: the data-protection keychain needs a signed app with a keychain access group, which `swift test` doesn't have. Check it in the first signed app build.
- There is no real `Burrow.open(_:)` yet; it arrives with the assembly once the network, sync and social modules exist. Until then apps open `FakeBurrow`.
