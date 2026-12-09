use std::{sync::Arc, time::Duration};

use iroh::{Endpoint, EndpointAddr, SecretKey, endpoint::presets};

use super::{ALPN, Answer, Ask, MAX_FRAME};
use crate::{Error, Settings, node::relay_mode, proxy::Bridge};

const WAIT: Duration = Duration::from_secs(30);

pub(crate) struct Relayed {
    pub(crate) endpoint: Endpoint,
    _bridge: Option<Bridge>,
}

pub(crate) async fn relayed(settings: &Settings, secret: SecretKey, serve: bool) -> Result<Relayed, Error> {
    let bridge = match &settings.proxy {
        Some(proxy) => Some(Bridge::start(proxy.clone(), None).await?),
        None => None,
    };
    let mut builder = Endpoint::builder(presets::Minimal)
        .crypto_provider(Arc::new(rustls::crypto::aws_lc_rs::default_provider()))
        .secret_key(secret)
        .relay_mode(relay_mode(&settings.relays)?)
        .clear_ip_transports()
        .portmapper_config(iroh::endpoint::PortmapperConfig::Disabled);
    if serve {
        builder = builder.alpns(vec![ALPN.to_vec()]);
    }
    if let Some(bridge) = &bridge {
        builder = builder.proxy_url(bridge.url().clone());
    }
    Ok(Relayed { endpoint: builder.bind().await?, _bridge: bridge })
}

async fn ask(settings: &Settings, to: &EndpointAddr, question: &Ask) -> Result<Answer, Error> {
    let relayed = relayed(settings, SecretKey::generate(), false).await?;
    let answer = tokio::time::timeout(WAIT, async {
        let connection = relayed.endpoint.connect(to.clone(), ALPN).await?;
        let (mut send, mut receive) = connection.open_bi().await.map_err(|e| Error::Network(e.to_string()))?;
        send.write_all(&postcard::to_stdvec(question).expect("encodes")).await.map_err(|e| Error::Network(e.to_string()))?;
        send.finish().map_err(|e| Error::Network(e.to_string()))?;
        let bytes = receive.read_to_end(MAX_FRAME * 64).await.map_err(|e| Error::Network(e.to_string()))?;
        connection.close(0u32.into(), b"done");
        crate::strict::<Answer>(&bytes).ok_or_else(|| Error::Stream("not a mailbox answer".into()))
    })
    .await
    .map_err(|_| Error::Network("the mailbox did not answer".into()))?;
    relayed.endpoint.close().await;
    answer
}

fn done(answer: Answer) -> Result<(), Error> {
    match answer {
        Answer::Done => Ok(()),
        Answer::Refused(why) => Err(Error::Refused(why)),
        Answer::Items(_) => Err(Error::Stream("a mailbox answered out of turn".into())),
    }
}

pub(crate) async fn register(settings: &Settings, to: &EndpointAddr, question: &Ask) -> Result<(), Error> {
    done(ask(settings, to, question).await?)
}

pub(crate) async fn deposit(settings: &Settings, to: &EndpointAddr, mailbox: [u8; 32], token: [u8; 32], item: &[u8]) -> Result<(), Error> {
    let item = super::pad(item).ok_or_else(|| Error::Refused("too big for a mailbox".into()))?;
    done(ask(settings, to, &Ask::Deposit { mailbox, token, item }).await?)
}

pub(crate) async fn fetch(settings: &Settings, to: &EndpointAddr, question: &Ask) -> Result<Vec<Vec<u8>>, Error> {
    match ask(settings, to, question).await? {
        Answer::Items(items) => Ok(items.iter().filter_map(|padded| super::unpad(padded).map(<[u8]>::to_vec)).collect()),
        Answer::Refused(why) => Err(Error::Refused(why)),
        Answer::Done => Ok(Vec::new()),
    }
}
