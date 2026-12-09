use mailparse::MailHeaderMap;
use pgp::{
    composed::{ArmorOptions, Message, MessageBuilder},
    crypto::{hash::HashAlgorithm, sym::SymmetricKeyAlgorithm},
    types::{Password, StringToKey},
};

use crate::Item;

const S2K_COUNT: u8 = 0;

pub(crate) fn compose(from: &str, to: &str, key: &[u8; 32], items: &[Item], now: u64) -> Option<Vec<u8>> {
    if items.is_empty() || items.len() > super::MAX_ITEMS {
        return None;
    }
    let padded = crate::mailbox::pad(&postcard::to_stdvec(items).ok()?)?;
    let armored = seal(key, padded)?;
    let boundary = data_encoding::HEXLOWER.encode(&crate::suite::random::<16>());
    let id = data_encoding::HEXLOWER.encode(&crate::suite::random::<16>());
    let domain = from.rsplit_once('@').map_or("localhost", |(_, d)| d);
    let mail = format!(
        "From: <{from}>\r\nTo: <{to}>\r\nSubject: [...]\r\nDate: {date}\r\nMessage-ID: <{id}@{domain}>\r\nMIME-Version: 1.0\r\n\
         Content-Type: multipart/encrypted; protocol=\"application/pgp-encrypted\"; boundary=\"{boundary}\"\r\n\r\n\
         --{boundary}\r\nContent-Type: application/pgp-encrypted\r\nContent-Description: PGP/MIME version identification\r\n\r\nVersion: 1\r\n\r\n\
         --{boundary}\r\nContent-Type: application/octet-stream; name=\"encrypted.asc\"\r\nContent-Description: OpenPGP encrypted message\r\n\
         Content-Disposition: inline; filename=\"encrypted.asc\"\r\n\r\n{armored}\r\n--{boundary}--\r\n",
        date = date(now),
        armored = armored.trim_end().replace("\r\n", "\n").replace('\n', "\r\n"),
    );
    Some(mail.into_bytes())
}

fn seal(key: &[u8; 32], payload: Vec<u8>) -> Option<String> {
    let mut rng = rand::rngs::OsRng;
    let mut builder = MessageBuilder::from_bytes("", payload).seipd_v1(&mut rng, SymmetricKeyAlgorithm::AES256);
    builder.encrypt_with_password(StringToKey::new_iterated(&mut rng, HashAlgorithm::Sha256, S2K_COUNT), &password(key)).ok()?;
    builder.to_armored_string(rng, ArmorOptions { headers: None, include_checksum: false }).ok()
}

fn password(key: &[u8; 32]) -> Password {
    Password::from(key.as_slice())
}

pub(crate) fn open(raw: &[u8], key: &[u8; 32]) -> Option<Vec<Item>> {
    let mail = mailparse::parse_mail(raw).ok()?;
    if !mail.ctype.mimetype.eq_ignore_ascii_case("multipart/encrypted") || mail.subparts.len() != 2 {
        return None;
    }
    let armored = mail.subparts[1].get_body().ok()?;
    let (message, _) = Message::from_string(&armored).ok()?;
    let mut opened = message.decrypt_with_password(&password(key)).ok()?;
    let padded = opened.as_data_vec().ok()?;
    let items: Vec<Item> = crate::strict(crate::mailbox::unpad(&padded)?)?;
    (!items.is_empty() && items.len() <= super::MAX_ITEMS).then_some(items)
}

pub(crate) fn sender(header: &[u8]) -> Option<String> {
    let (headers, _) = mailparse::parse_headers(header).ok()?;
    let from = headers.get_first_header("From")?;
    mailparse::addrparse_header(from).ok()?.extract_single_info().map(|info| info.addr.to_lowercase())
}

pub(super) fn date(now: u64) -> String {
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
