// SPDX-License-Identifier: MIT OR Apache-2.0

//! The two traits this crate needs from `p2panda-core`, defined here as upstream defines them.
use std::fmt::{Debug, Display};
use std::hash::Hash as StdHash;

use serde::{Deserialize, Serialize};

/// Identifier of an operation author.
pub trait Author:
    Copy
    + Clone
    + Display
    + Debug
    + PartialEq
    + Eq
    + Ord
    + StdHash
    + Serialize
    + for<'de> Deserialize<'de>
{
}

/// Identifier of a single operation.
pub trait OperationId: Copy + Clone + Display + Debug + PartialEq + Eq + Ord + StdHash {}

#[cfg(any(test, feature = "test_utils"))]
impl Author for char {}

#[cfg(any(test, feature = "test_utils"))]
impl OperationId for u32 {}

#[cfg(any(test, feature = "test_utils"))]
impl OperationId for &str {}

#[cfg(any(test, feature = "test_utils"))]
pub mod cbor {
    use serde::{Serialize, de::DeserializeOwned};

    pub fn encode_cbor<T: Serialize>(
        value: &T,
    ) -> Result<Vec<u8>, ciborium::ser::Error<std::io::Error>> {
        let mut bytes = Vec::new();
        ciborium::ser::into_writer(value, &mut bytes)?;
        Ok(bytes)
    }

    pub fn decode_cbor<T: DeserializeOwned>(
        bytes: &[u8],
    ) -> Result<T, ciborium::de::Error<std::io::Error>> {
        ciborium::de::from_reader(bytes)
    }
}
