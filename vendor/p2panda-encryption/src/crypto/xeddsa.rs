// SPDX-License-Identifier: MIT OR Apache-2.0

pub use crate::crypto::signature::{
    Signature as XSignature, SignatureError as XEdDSAError, sign as xeddsa_sign,
    verify as xeddsa_verify,
};
