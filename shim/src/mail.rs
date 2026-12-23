use std::{
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
    time::{Duration, Instant},
};

use async_smtp::{
    SendableEmail, SmtpClient, SmtpTransport,
    authentication::{Credentials, Mechanism},
};
use futures_util::TryStreamExt;
use mailparse::MailHeaderMap;
use pgp::{
    composed::{ArmorOptions, Esk, Message, MessageBuilder},
    crypto::{hash::HashAlgorithm, sym::SymmetricKeyAlgorithm},
    types::{Password, StringToKey},
};
use tokio::io::{AsyncRead, AsyncWrite, BufStream, ReadBuf};

use crate::{
    Probe, ShimError,
    proxy::{self, Proxy, Stream},
};

const TIME: Duration = Duration::from_secs(30);
const MAX_MAIL: usize = 4 << 20;
const MAX_PAGE: usize = 8 << 20;
const MAX_ACCOUNT: usize = 64 << 10;
const KEY_HASH: HashAlgorithm = HashAlgorithm::Sha256;
const KEY_ROUNDS: u8 = 0;

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq)]
pub enum MailSecurity {
    Tls,
    StartTls,
    Plain,
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct MailServer {
    pub host: String,
    pub port: u16,
    pub security: MailSecurity,
}

#[derive(uniffi::Record, Clone)]
pub struct MailAccount {
    pub address: String,
    pub login: String,
    pub password: String,
    pub imap: MailServer,
    pub smtp: MailServer,
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct MailPage {
    pub mails: Vec<FetchedMail>,
    pub skipped: Vec<u32>,
}

#[uniffi::export]
pub fn mail_limit() -> u64 {
    MAX_MAIL as u64
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct FetchedMail {
    pub uid: u32,
    pub from: String,
    pub raw: Vec<u8>,
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn create_chatmail_account(relay: String, proxy: Option<String>) -> Result<MailAccount, ShimError> {
    #[derive(serde::Deserialize)]
    struct Created {
        email: String,
        password: String,
    }
    let relay = relay.trim().trim_end_matches('.').to_lowercase();
    let url = url::Url::parse(&format!("https://{relay}/new")).map_err(ShimError::invalid)?;
    let mut builder = reqwest::Client::builder().tls_backend_preconfigured(crate::board::web_tls()).timeout(TIME);
    if let Some(proxy) = proxy {
        builder = builder.proxy(reqwest::Proxy::all(proxy).map_err(ShimError::invalid)?);
    }
    let answer = builder.build().map_err(ShimError::failed)?.post(url).send().await.map_err(ShimError::unreachable)?;
    if !answer.status().is_success() {
        return Err(ShimError::unreachable(format!("{relay} answered {}", answer.status())));
    }
    let created: Created = serde_json::from_slice(&crate::board::body(answer, MAX_ACCOUNT).await?).map_err(ShimError::failed)?;
    let server = |port| MailServer { host: relay.clone(), port, security: MailSecurity::Tls };
    Ok(MailAccount { address: created.email.clone(), login: created.email, password: created.password, imap: server(993), smtp: server(465) })
}

#[uniffi::export]
pub fn seal_mail(from: String, to: String, key: Vec<u8>, payload: Vec<u8>, now: u64) -> Result<Vec<u8>, ShimError> {
    let derivation = StringToKey::new_iterated(rand::rngs::OsRng, KEY_HASH, KEY_ROUNDS);
    sealed(&from, &to, &key, payload, now, derivation)
}

fn sealed(from: &str, to: &str, key: &[u8], payload: Vec<u8>, now: u64, derivation: StringToKey) -> Result<Vec<u8>, ShimError> {
    let key = password(key)?;
    let mut rng = rand::rngs::OsRng;
    let mut builder = MessageBuilder::from_bytes("", payload).seipd_v1(&mut rng, SymmetricKeyAlgorithm::AES256);
    builder.encrypt_with_password(derivation, &key).map_err(ShimError::failed)?;
    let armored = builder.to_armored_string(rng, ArmorOptions { headers: None, include_checksum: false }).map_err(ShimError::failed)?;
    let boundary = data_encoding::HEXLOWER.encode(&random::<16>());
    let id = data_encoding::HEXLOWER.encode(&random::<16>());
    let domain = from.rsplit_once('@').map_or("localhost", |(_, domain)| domain);
    let mail = format!(
        "From: <{from}>\r\nTo: <{to}>\r\nSubject: [...]\r\nDate: {date}\r\nMessage-ID: <{id}@{domain}>\r\nMIME-Version: 1.0\r\n\
         Content-Type: multipart/encrypted; protocol=\"application/pgp-encrypted\"; boundary=\"{boundary}\"\r\n\r\n\
         --{boundary}\r\nContent-Type: application/pgp-encrypted\r\nContent-Description: PGP/MIME version identification\r\n\r\nVersion: 1\r\n\r\n\
         --{boundary}\r\nContent-Type: application/octet-stream; name=\"encrypted.asc\"\r\nContent-Description: OpenPGP encrypted message\r\n\
         Content-Disposition: inline; filename=\"encrypted.asc\"\r\n\r\n{armored}\r\n--{boundary}--\r\n",
        date = date(now),
        armored = armored.trim_end().replace("\r\n", "\n").replace('\n', "\r\n"),
    );
    Ok(mail.into_bytes())
}

#[uniffi::export]
pub fn open_mail(raw: Vec<u8>, key: Vec<u8>) -> Option<Vec<u8>> {
    let key = password(&key).ok()?;
    let mail = mailparse::parse_mail(&raw).ok()?;
    if !mail.ctype.mimetype.eq_ignore_ascii_case("multipart/encrypted") || mail.subparts.len() != 2 {
        return None;
    }
    let armored = mail.subparts[1].get_body().ok()?;
    let (message, _) = Message::from_string(&armored).ok()?;
    let Message::Encrypted { esk, .. } = &message else { return None };
    if !matches!(esk.as_slice(), [Esk::SymKeyEncryptedSessionKey(session)] if session.s2k().is_some_and(cheap)) {
        return None;
    }
    let mut opened = message.decrypt_with_password(&key).ok()?;
    opened.as_data_vec().ok()
}

fn cheap(derivation: &StringToKey) -> bool {
    matches!(derivation, StringToKey::IteratedAndSalted { hash_alg: KEY_HASH, count: KEY_ROUNDS, .. })
}

fn password(key: &[u8]) -> Result<Password, ShimError> {
    (key.len() == 32).then(|| Password::from(key)).ok_or_else(|| ShimError::invalid("a mail key is 32 bytes"))
}

fn random<const N: usize>() -> [u8; N] {
    let mut bytes = [0; N];
    getrandom::fill(&mut bytes).expect("the system has randomness");
    bytes
}

#[derive(uniffi::Object)]
pub struct Mailbox {
    account: MailAccount,
    proxy: Option<Proxy>,
}

#[uniffi::export(async_runtime = "tokio")]
impl Mailbox {
    #[uniffi::constructor]
    pub fn new(account: MailAccount, proxy: Option<String>) -> Result<Arc<Self>, ShimError> {
        Ok(Arc::new(Self { account, proxy: proxy.as_deref().map(Proxy::parse).transpose()? }))
    }

    pub async fn send(&self, to: String, mail: Vec<u8>) -> Result<(), ShimError> {
        if mail.len() > MAX_MAIL {
            return Err(ShimError::TooLarge { limit: MAX_MAIL as u64 });
        }
        let mut transport = self.smtp().await?;
        let address = |text: &str| async_smtp::EmailAddress::new(text.to_owned()).map_err(ShimError::invalid);
        let envelope = async_smtp::Envelope::new(Some(address(&self.account.address)?), vec![address(&to)?]).map_err(ShimError::invalid)?;
        timed(transport.send(SendableEmail::new(envelope, mail))).await?;
        let _ = tokio::time::timeout(TIME, transport.quit()).await;
        Ok(())
    }

    pub async fn open(&self) -> Result<Arc<Inbox>, ShimError> {
        let mut session = self.imap().await?;
        timed(session.select("INBOX")).await?;
        Ok(Arc::new(Inbox { session: tokio::sync::Mutex::new(session) }))
    }

    pub async fn probe(&self) -> Probe {
        let started = Instant::now();
        let reached = match self.imap().await {
            Ok(mut session) => {
                let _ = tokio::time::timeout(TIME, session.logout()).await;
                true
            }
            Err(_) => false,
        };
        Probe { target: self.account.address.clone(), reached, millis: started.elapsed().as_millis() as u64 }
    }
}

#[derive(uniffi::Object)]
pub struct Inbox {
    session: tokio::sync::Mutex<async_imap::Session<Link>>,
}

#[uniffi::export(async_runtime = "tokio")]
impl Inbox {
    pub async fn fetch(&self, limit: u32) -> Result<MailPage, ShimError> {
        let mut session = self.session.lock().await;
        let mut page = MailPage { mails: Vec::new(), skipped: Vec::new() };
        let sizes: Vec<_> = timed(async { session.uid_fetch("1:*", "(UID RFC822.SIZE)").await?.try_collect::<Vec<_>>().await }).await?;
        let mut wanted = Vec::new();
        for fetch in &sizes {
            let Some(uid) = fetch.uid else { continue };
            match fetch.size {
                Some(size) if size as usize <= MAX_MAIL => wanted.push((uid, size as usize)),
                _ => page.skipped.push(uid),
            }
        }
        wanted.sort_unstable();
        let mut bytes = 0;
        let fitting = wanted.iter().take(limit as usize).take_while(|(_, size)| {
            bytes += size;
            bytes <= MAX_PAGE
        });
        let wanted: Vec<_> = fitting.map(|(uid, _)| uid).collect();
        if !wanted.is_empty() {
            let set = wanted.iter().map(ToString::to_string).collect::<Vec<_>>().join(",");
            let bodies: Vec<_> = timed(async { session.uid_fetch(&set, "BODY.PEEK[]").await?.try_collect::<Vec<_>>().await }).await?;
            for body in &bodies {
                let (Some(uid), Some(raw)) = (body.uid, body.body()) else { continue };
                if raw.len() > MAX_MAIL {
                    page.skipped.push(uid);
                    continue;
                }
                page.mails.push(FetchedMail { uid, from: sender(raw).unwrap_or_default(), raw: raw.to_vec() });
            }
        }
        page.skipped.sort_unstable();
        Ok(page)
    }

    pub async fn delete(&self, uids: Vec<u32>) -> Result<(), ShimError> {
        if uids.is_empty() {
            return Ok(());
        }
        let mut session = self.session.lock().await;
        let set = uids.iter().map(u32::to_string).collect::<Vec<_>>().join(",");
        timed(async { session.uid_store(&set, "+FLAGS.SILENT (\\Deleted)").await?.try_collect::<Vec<_>>().await }).await?;
        timed(async { session.expunge().await?.try_collect::<Vec<_>>().await }).await?;
        Ok(())
    }

    pub async fn close(&self) {
        let _ = tokio::time::timeout(TIME, self.session.lock().await.logout()).await;
    }
}

struct Link(Box<dyn Stream>);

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

async fn timed<T, E: std::fmt::Display>(work: impl Future<Output = Result<T, E>>) -> Result<T, ShimError> {
    tokio::time::timeout(TIME, work).await.map_err(|_| ShimError::unreachable("no answer within 30 s"))?.map_err(ShimError::unreachable)
}

async fn upgrade(link: Link, host: &str) -> Result<Link, ShimError> {
    let name = rustls::pki_types::ServerName::try_from(host.to_owned()).map_err(ShimError::invalid)?;
    let connector = tokio_rustls::TlsConnector::from(Arc::new(crate::board::web_tls()));
    Ok(Link(Box::new(timed(connector.connect(name, link)).await?)))
}

impl Mailbox {
    async fn reach(&self, server: &MailServer) -> Result<Link, ShimError> {
        let link = Link(Box::new(timed(proxy::connect(self.proxy.as_ref(), &server.host, server.port)).await?));
        match server.security {
            MailSecurity::Tls => upgrade(link, &server.host).await,
            MailSecurity::StartTls | MailSecurity::Plain => Ok(link),
        }
    }

    async fn imap(&self) -> Result<async_imap::Session<Link>, ShimError> {
        let server = &self.account.imap;
        let mut client = async_imap::Client::new(self.reach(server).await?);
        if timed(client.read_response()).await?.is_none() {
            return Err(ShimError::unreachable("the server closed before greeting"));
        }
        if server.security == MailSecurity::StartTls {
            timed(client.run_command_and_check_ok("STARTTLS", None)).await?;
            client = async_imap::Client::new(upgrade(client.into_inner(), &server.host).await?);
        }
        match tokio::time::timeout(TIME, client.login(&self.account.login, &self.account.password)).await {
            Err(_) => Err(ShimError::unreachable("no answer to the login within 30 s")),
            Ok(Ok(session)) => Ok(session),
            Ok(Err((error, _))) => Err(ShimError::failed(error)),
        }
    }

    async fn smtp(&self) -> Result<SmtpTransport<BufStream<Link>>, ShimError> {
        let server = &self.account.smtp;
        let mut transport = timed(SmtpTransport::new(SmtpClient::new(), BufStream::new(self.reach(server).await?))).await?;
        if server.security == MailSecurity::StartTls {
            let link = timed(transport.starttls()).await?.into_inner();
            let link = upgrade(link, &server.host).await?;
            transport = timed(SmtpTransport::new(SmtpClient::new().without_greeting(), BufStream::new(link))).await?;
        }
        let credentials = Credentials::new(self.account.login.clone(), self.account.password.clone());
        timed(transport.try_login(&credentials, &[Mechanism::Plain, Mechanism::Login])).await?;
        Ok(transport)
    }
}

fn sender(raw: &[u8]) -> Option<String> {
    let (headers, _) = mailparse::parse_headers(raw).ok()?;
    let from = headers.get_first_header("From")?;
    mailparse::addrparse_header(from).ok()?.extract_single_info().map(|info| info.addr.to_lowercase())
}

fn date(now: u64) -> String {
    const DAYS: [&str; 7] = ["Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"];
    const MONTHS: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
    let days = now / 86_400;
    let seconds = now % 86_400;
    let shifted = days as i64 + 719_468;
    let era = shifted.div_euclid(146_097);
    let of_era = shifted.rem_euclid(146_097);
    let year_of_era = (of_era - of_era / 1460 + of_era / 36_524 - of_era / 146_096) / 365;
    let of_year = of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let shifted_month = (5 * of_year + 2) / 153;
    let day = of_year - (153 * shifted_month + 2) / 5 + 1;
    let month = if shifted_month < 10 { shifted_month + 3 } else { shifted_month - 9 };
    let year = year_of_era + era * 400 + i64::from(month <= 2);
    format!(
        "{}, {day} {} {year} {:02}:{:02}:{:02} +0000",
        DAYS[(days % 7) as usize],
        MONTHS[(month - 1) as usize],
        seconds / 3600,
        seconds % 3600 / 60,
        seconds % 60
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    const KEY: [u8; 32] = [7; 32];

    fn opened(derivation: StringToKey) -> Option<Vec<u8>> {
        let mail = sealed("ann@test.example", "ben@test.example", &KEY, b"hello".to_vec(), 0, derivation).expect("a sealed mail");
        open_mail(mail, KEY.to_vec())
    }

    #[test]
    fn mail_opens_with_the_derivation_burrow_seals_with() {
        let mail = seal_mail("ann@test.example".into(), "ben@test.example".into(), KEY.to_vec(), b"hello".to_vec(), 0).expect("a sealed mail");
        assert_eq!(open_mail(mail, KEY.to_vec()), Some(b"hello".to_vec()));
    }

    #[test]
    fn mail_that_asks_for_an_expensive_derivation_stays_closed() {
        assert_eq!(opened(StringToKey::Argon2 { salt: [1; 16], t: 1, p: 1, m_enc: 4 }), None);
        assert_eq!(opened(StringToKey::new_iterated(rand::rngs::OsRng, KEY_HASH, 255)), None);
    }
}
