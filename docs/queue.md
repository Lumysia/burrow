# Queue

Known gaps and rare issues, in no particular order.

- The listener's device keys (not its person) are still shown to any dialler that completes the KEM step.
- X-Wing comes from RustCrypto; move it to AWS-LC's verified ML-KEM once `aws-lc-rs` offers X-Wing or key generation from a seed.
