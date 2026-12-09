use super::*;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Relays {
    #[default]
    Public,
    Also(Vec<String>),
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
    pub proxy: crate::Route,
    pub direct_too: bool,
    pub dht: bool,
    pub bootstrap: Vec<String>,
    pub nostr: Vec<String>,
    pub pkarr: Vec<String>,
    pub lan: bool,
    pub data: Option<std::path::PathBuf>,
    pub storage: Option<u64>,
    pub mail_relays: Vec<String>,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            relays: Relays::Public,
            proxy: crate::Route::default(),
            direct_too: false,
            dht: true,
            bootstrap: Vec::new(),
            nostr: crate::NOSTR_RELAYS.iter().map(|url| url.to_string()).collect(),
            pkarr: crate::PKARR_RELAYS.iter().map(|url| url.to_string()).collect(),
            lan: true,
            data: None,
            storage: None,
            mail_relays: crate::ffi::default_mail_relays(),
        }
    }
}

pub(crate) fn relay_mode(relays: &Relays) -> Result<RelayMode, Error> {
    Ok(match relays {
        Relays::Public => RelayMode::Default,
        Relays::None => RelayMode::Disabled,
        Relays::Own(urls) => RelayMode::Custom(urls.iter().map(|url| relay(url)).collect::<Result<RelayMap, _>>()?),
        Relays::Also(urls) => {
            let map = RelayMode::Default.relay_map();
            map.extend(&urls.iter().map(|url| relay(url)).collect::<Result<RelayMap, _>>()?);
            RelayMode::Custom(map)
        }
    })
}

pub(crate) fn relay(text: &str) -> Result<RelayConfig, Error> {
    let mut url = url::Url::parse(text).map_err(|_| Error::Relay(text.into()))?;
    let token = url.query_pairs().find(|(name, _)| name == "token").map(|(_, value)| value.into_owned());
    url.set_query(None);
    let config = RelayConfig::from(RelayUrl::from(url));
    Ok(match token {
        Some(token) => config.with_auth_token(token),
        None => config,
    })
}

#[cfg(test)]
#[test]
fn extra_relays_come_on_top_of_the_public_ones() {
    let public = relay_mode(&Relays::Public).unwrap().relay_map();
    let mode = relay_mode(&Relays::Also(vec!["https://relay.example.org/?token=t".into()])).unwrap();
    let urls: Vec<String> = mode.relay_map().urls::<Vec<_>>().iter().map(ToString::to_string).collect();
    assert_eq!(urls.len(), public.len() + 1);
    assert!(urls.contains(&"https://relay.example.org/".to_string()));
}
