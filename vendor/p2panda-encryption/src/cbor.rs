use serde::{Serialize, de::DeserializeOwned};

#[derive(Debug, thiserror::Error)]
#[error("could not encode as CBOR: {0}")]
pub struct EncodeError(String);

#[derive(Debug, thiserror::Error)]
#[error("could not decode CBOR: {0}")]
pub struct DecodeError(String);

pub fn encode_cbor<T: Serialize>(value: &T) -> Result<Vec<u8>, EncodeError> {
    let mut bytes = Vec::new();
    ciborium::ser::into_writer(value, &mut bytes).map_err(|e| EncodeError(e.to_string()))?;
    Ok(bytes)
}

pub fn decode_cbor<T: DeserializeOwned>(bytes: &[u8]) -> Result<T, DecodeError> {
    ciborium::de::from_reader(bytes).map_err(|e| DecodeError(e.to_string()))
}
