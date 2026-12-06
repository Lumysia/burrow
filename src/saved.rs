use serde::{Deserialize, Serialize};

use crate::{Circle, DeviceList, suite::CryptoError};

const FORMAT: u16 = 2;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Saved {
    pub list: Option<DeviceList>,
    pub history: Vec<DeviceList>,
    pub circle: Circle,
}

#[derive(Serialize, Deserialize)]
struct Encoded {
    format: u16,
    list: Option<DeviceList>,
    history: Vec<DeviceList>,
    circle: Vec<u8>,
}

impl Saved {
    pub fn new(list: Option<DeviceList>, circle: Circle) -> Self {
        Self { history: list.iter().cloned().collect(), list, circle }
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        let encoded = Encoded { format: FORMAT, list: self.list.clone(), history: self.history.clone(), circle: self.circle.to_bytes() };
        postcard::to_stdvec(&encoded).expect("a saved state encodes")
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self, CryptoError> {
        let Encoded { format, list, history, circle } = crate::strict(bytes).ok_or(CryptoError::Malformed)?;
        if format != FORMAT {
            return Err(CryptoError::Malformed);
        }
        if let Some(list) = &list {
            list.verify()?;
        }
        if history.iter().any(|l| l.verify().is_err() || list.as_ref().is_none_or(|list| l.person() != list.person())) {
            return Err(CryptoError::Malformed);
        }
        Ok(Self { list, history, circle: Circle::from_bytes(&circle)? })
    }
}
