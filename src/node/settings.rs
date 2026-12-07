use super::*;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Relays {
    #[default]
    Public,
    Own(Vec<String>),
    None,
}

#[derive(Clone, Debug)]
pub(crate) enum Install {
    Change,
    Follow(Vec<DeviceList>),
    Moved { lists: Vec<DeviceList>, from: Box<DeviceList>, statement: Box<crate::Rollover> },
    Followed { from: Box<DeviceList>, statement: Box<crate::Rollover> },
    Adopted(Vec<DeviceList>),
}

#[derive(Clone)]
pub struct Settings {
    pub relays: Relays,
    pub proxy: Option<crate::Proxy>,
    pub dht: bool,
    pub bootstrap: Vec<String>,
    pub nostr: Vec<String>,
    pub lan: bool,
    pub data: Option<std::path::PathBuf>,
    pub storage: Option<u64>,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            relays: Relays::Public,
            proxy: None,
            dht: true,
            bootstrap: Vec::new(),
            nostr: crate::NOSTR_RELAYS.iter().map(|url| url.to_string()).collect(),
            lan: true,
            data: None,
            storage: None,
        }
    }
}

pub(crate) fn relay_mode(relays: &Relays) -> Result<RelayMode, Error> {
    Ok(match relays {
        Relays::Public => RelayMode::Default,
        Relays::None => RelayMode::Disabled,
        Relays::Own(urls) => RelayMode::Custom(urls.iter().map(|url| relay(url)).collect::<Result<RelayMap, _>>()?),
    })
}

fn relay(text: &str) -> Result<RelayConfig, Error> {
    let mut url = url::Url::parse(text).map_err(|_| Error::Relay(text.into()))?;
    let token = url.query_pairs().find(|(name, _)| name == "token").map(|(_, value)| value.into_owned());
    url.set_query(None);
    let config = RelayConfig::from(RelayUrl::from(url));
    Ok(match token {
        Some(token) => config.with_auth_token(token),
        None => config,
    })
}
