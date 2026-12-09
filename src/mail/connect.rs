use std::{
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
    time::Duration,
};

use async_smtp::{
    SendableEmail, SmtpClient, SmtpTransport,
    authentication::{Credentials, Mechanism},
};
use tokio::io::{AsyncRead, AsyncWrite, BufStream, ReadBuf};

use super::{MailAccount, MailSecurity, MailServer};
use crate::{Route, proxy::Stream};

const TIME: Duration = Duration::from_secs(30);

pub(crate) struct Link(Box<dyn Stream>);

impl std::fmt::Debug for Link {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Link")
    }
}

impl AsyncRead for Link {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.0).poll_read(cx, buf)
    }
}

impl AsyncWrite for Link {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<std::io::Result<usize>> {
        Pin::new(&mut self.0).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.0).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.0).poll_shutdown(cx)
    }
}

#[derive(Debug)]
pub(crate) enum Failure {
    Rejected(String),
    Network(String),
}

impl std::fmt::Display for Failure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Failure::Rejected(why) => write!(f, "the server refused the login: {why}"),
            Failure::Network(why) => f.write_str(why),
        }
    }
}

fn network(error: impl std::fmt::Display) -> Failure {
    Failure::Network(error.to_string())
}

async fn timed<T, E: std::fmt::Display>(work: impl Future<Output = Result<T, E>>) -> Result<T, Failure> {
    tokio::time::timeout(TIME, work).await.map_err(|_| Failure::Network("no answer within 30 s".into()))?.map_err(network)
}

async fn upgrade(link: Link, host: &str) -> Result<Link, Failure> {
    let tls = crate::web_tls().ok_or_else(|| Failure::Network("no TLS setup".into()))?;
    let name = rustls::pki_types::ServerName::try_from(host.to_owned()).map_err(network)?;
    let stream = timed(tokio_rustls::TlsConnector::from(Arc::new(tls)).connect(name, link)).await?;
    Ok(Link(Box::new(stream)))
}

async fn reach(route: &Route, server: &MailServer) -> Result<Link, Failure> {
    let link = Link(timed(route.connect(&server.host, server.port)).await?);
    match server.security {
        MailSecurity::Tls => upgrade(link, &server.host).await,
        MailSecurity::StartTls | MailSecurity::Plain => Ok(link),
    }
}

pub(crate) type Imap = async_imap::Session<Link>;

pub(crate) async fn imap(route: &Route, account: &MailAccount) -> Result<Imap, Failure> {
    let link = reach(route, &account.imap).await?;
    let mut client = async_imap::Client::new(link);
    if timed(client.read_response()).await?.is_none() {
        return Err(Failure::Network("the server closed before greeting".into()));
    }
    if account.imap.security == MailSecurity::StartTls {
        timed(client.run_command_and_check_ok("STARTTLS", None)).await?;
        client = async_imap::Client::new(upgrade(client.into_inner(), &account.imap.host).await?);
    }
    match tokio::time::timeout(TIME, client.login(&account.login, &account.password)).await {
        Err(_) => Err(Failure::Network("no answer to the login within 30 s".into())),
        Ok(Ok(session)) => Ok(session),
        Ok(Err((async_imap::error::Error::No(why) | async_imap::error::Error::Bad(why), _))) => Err(Failure::Rejected(why)),
        Ok(Err((error, _))) => Err(network(error)),
    }
}

pub(crate) struct Smtp(SmtpTransport<BufStream<Link>>);

pub(crate) async fn smtp(route: &Route, account: &MailAccount) -> Result<Smtp, Failure> {
    let link = reach(route, &account.smtp).await?;
    let mut transport = timed(SmtpTransport::new(SmtpClient::new(), BufStream::new(link))).await?;
    if account.smtp.security == MailSecurity::StartTls {
        let link = timed(transport.starttls()).await?.into_inner();
        let link = upgrade(link, &account.smtp.host).await?;
        transport = timed(SmtpTransport::new(SmtpClient::new().without_greeting(), BufStream::new(link))).await?;
    }
    let credentials = Credentials::new(account.login.clone(), account.password.clone());
    match tokio::time::timeout(TIME, transport.try_login(&credentials, &[Mechanism::Plain, Mechanism::Login])).await {
        Err(_) => Err(Failure::Network("no answer to the login within 30 s".into())),
        Ok(Err(async_smtp::error::Error::Permanent(why))) => Err(Failure::Rejected(why.message.join(" "))),
        Ok(Err(error)) => Err(network(error)),
        Ok(Ok(())) => Ok(Smtp(transport)),
    }
}

impl Smtp {
    pub(crate) async fn send(&mut self, from: &str, to: &str, mail: Vec<u8>) -> Result<(), Failure> {
        let address = |a: &str| async_smtp::EmailAddress::new(a.to_owned()).map_err(network);
        let envelope = async_smtp::Envelope::new(Some(address(from)?), vec![address(to)?]).map_err(network)?;
        timed(self.0.send(SendableEmail::new(envelope, mail))).await.map(|_| ())
    }

    pub(crate) async fn quit(mut self) {
        let _ = tokio::time::timeout(TIME, self.0.quit()).await;
    }
}
