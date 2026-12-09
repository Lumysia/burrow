use super::*;
use crate::{Device, Draft, Item};

fn item(text: &str) -> Item {
    let sender = Device::generate();
    let recipient = Device::generate();
    let draft =
        Draft { from: crate::Identity::generate().id(), to: crate::Identity::generate().id(), sent: 1, kind: 1, content: text.as_bytes() };
    Item::seal(&sender, draft, &[recipient.public()]).expect("an item seals")
}

fn packets(payload: &[u8]) -> Option<Vec<u8>> {
    let byte = |i: usize| payload.get(i).copied().map(usize::from);
    let mut tags = Vec::new();
    let mut i = 0;
    while i < payload.len() {
        let first = byte(i)?;
        if first & 0xC0 != 0xC0 {
            return None;
        }
        tags.push((first & 0x3F) as u8);
        i += 1;
        while (224..255).contains(&byte(i)?) {
            i += 1 + (1 << (byte(i)? & 0x1F));
        }
        let length = match byte(i)? {
            octet @ 0..192 => {
                i += 1;
                octet
            }
            octet @ 192..224 => {
                i += 2;
                ((octet - 192) << 8) + byte(i - 1)? + 192
            }
            _ => {
                i += 5;
                u32::from_be_bytes(payload.get(i - 4..i)?.try_into().ok()?) as usize
            }
        };
        i += length;
    }
    (i == payload.len()).then_some(tags)
}

#[test]
fn a_mail_is_pgp_mime_as_chatmail_relays_require() {
    let key = crate::suite::random::<32>();
    let mail = compose("abc123xyz@relay.example", "def456uvw@other.example", &key, &[item("hello")], 1_700_000_000).expect("composes");
    let parsed = mailparse::parse_mail(&mail).expect("parses");
    assert_eq!(parsed.ctype.mimetype, "multipart/encrypted");
    assert_eq!(parsed.subparts.len(), 2);
    assert_eq!(parsed.subparts[0].ctype.mimetype, "application/pgp-encrypted");
    assert_eq!(parsed.subparts[0].get_body().expect("a body").trim(), "Version: 1");
    assert_eq!(parsed.subparts[1].ctype.mimetype, "application/octet-stream");
    let armored = parsed.subparts[1].get_body().expect("a body");
    let inner = armored.strip_prefix("-----BEGIN PGP MESSAGE-----\r\n").expect("armor starts the part");
    let inner = inner.trim_end_matches("\r\n").strip_suffix("-----END PGP MESSAGE-----").expect("armor ends the part");
    assert!(!inner.starts_with("Version: "), "no armor version header on outgoing mail");
    let encoded: String = inner.lines().filter(|l| !l.is_empty()).collect();
    let binary = data_encoding::BASE64.decode(encoded.as_bytes()).expect("base64");
    let tags = packets(&binary).expect("whole OpenPGP packets");
    assert_eq!(tags.last(), Some(&18), "ends with one SEIPD packet");
    assert!(tags[..tags.len() - 1].iter().all(|t| [1, 3].contains(t)), "only session key packets before it: {tags:?}");
    let text = String::from_utf8(mail.clone()).expect("ascii");
    assert!(text.contains("\r\nSubject: [...]\r\n") && !text.contains("hello"));
    assert!(!text.replace("\r\n", "").contains('\n'), "every line ends in CRLF");
}

#[test]
fn a_mail_opens_only_with_its_key() {
    let key = crate::suite::random::<32>();
    let items = vec![item("one"), item("two")];
    let mail = compose("a1@relay.example", "b2@relay.example", &key, &items, 1).expect("composes");
    assert_eq!(open(&mail, &key), Some(items));
    assert_eq!(open(&mail, &crate::suite::random::<32>()), None);
    assert_eq!(open(b"From: <a1@relay.example>\r\n\r\nhello", &key), None);
    assert_eq!(compose("a1@relay.example", "b2@relay.example", &key, &[], 1), None);
}

#[test]
fn the_sender_is_read_from_the_header() {
    assert_eq!(sender(b"From: Someone <Abc@Relay.Example>\r\n\r\n").as_deref(), Some("abc@relay.example"));
    assert_eq!(sender(b"From: abc@relay.example, def@relay.example\r\n\r\n"), None);
    assert_eq!(sender(b"Subject: none\r\n\r\n"), None);
}

#[test]
fn dates_follow_rfc_5322() {
    assert_eq!(envelope::date(0), "Thu, 1 Jan 1970 00:00:00 +0000");
    assert_eq!(envelope::date(1_709_210_096), "Thu, 29 Feb 2024 12:34:56 +0000");
}

#[test]
fn caps_hold_per_mail_per_sender_and_per_day() {
    let mut budget = Budget::default();
    let day = 20_000 * DAY;
    assert!(!budget.take("a@x.example", MAX_MAIL + 1, day), "one mail over the cap");
    for _ in 0..DAY_PER_SENDER / MAX_MAIL {
        assert!(budget.take("a@x.example", MAX_MAIL, day));
    }
    assert!(!budget.take("a@x.example", 1, day), "the sender is over its day");
    assert!(budget.take("b@x.example", 1, day), "another sender is not");
    assert!(budget.take("a@x.example", 1, day + DAY), "a new day starts fresh");
    let mut total = Budget::default();
    let senders = DAY_IN / DAY_PER_SENDER;
    for n in 0..senders {
        for _ in 0..DAY_PER_SENDER / MAX_MAIL {
            assert!(total.take(&format!("{n}@x.example"), MAX_MAIL, day));
        }
    }
    assert!(!total.take("late@x.example", 1, day), "the day's total is spent");
    assert!(total.send(DAY_OUT, day) && !total.send(1, day), "sending stops at its own cap");
}

#[test]
fn entries_take_the_newest_from_allowed_devices() {
    let (mine, theirs, stranger) = (Device::generate().endpoint(), Device::generate().endpoint(), Device::generate().endpoint());
    let mut book = MailBook::default();
    assert!(book.tell_own(mine, Some("Me1@Relay.Example"), 100));
    assert!(!book.tell_own(mine, Some("me1@relay.example"), 101), "the same address is no change");
    assert_eq!(book.address(&mine).map(|e| e.address.as_str()), Some("me1@relay.example"));
    let entry = |device, address: &str, at| MailEntry { device, address: address.into(), key: [7; 32], at };
    let allowed = |device: &EndpointId| *device == theirs;
    assert!(book.learn(vec![entry(theirs, "them@relay.example", 10), entry(stranger, "x@relay.example", 10)], allowed, 100));
    assert!(book.address(&stranger).is_none(), "a device not on an allowed list is ignored");
    assert!(!book.learn(vec![entry(theirs, "old@relay.example", 9)], allowed, 100), "older loses");
    assert!(!book.learn(vec![entry(theirs, "not an address", 11)], allowed, 100));
    assert!(!book.learn(vec![entry(theirs, "far@relay.example", 100 + 2 * crate::identity::SKEW)], allowed, 100), "far future");
    assert!(book.learn(vec![entry(theirs, "", 12)], allowed, 100), "an empty address withdraws");
    assert!(book.address(&theirs).is_none());
    assert!(book.tell_own(mine, None, 50), "turning off withdraws, stamped after the last");
    assert!(book.entries(|d| *d == mine)[0].at > 100);
}

#[test]
fn mailed_marks_last_while_the_item_waits() {
    let device = Device::generate().endpoint();
    let mut book = MailBook::default();
    book.mark(device, [[1; 16], [2; 16]], |_, id| *id == [1; 16]);
    assert!(book.mailed(&device, &[1; 16]) && !book.mailed(&device, &[2; 16]));
}

#[test]
fn accounts_are_checked_and_their_password_never_shows() {
    let account = MailAccount::on_relay("User1@Relay.Example".into(), "secret-password".into(), "relay.example");
    assert!(!format!("{account:?}").contains("secret-password"));
    assert_eq!(account.clone().checked().expect("fits").address, "user1@relay.example");
    assert!(account.hidden().password.is_empty());
    assert!(MailAccount { address: "no-at-sign".into(), ..account }.checked().is_err());
    assert!(MailKept::from_bytes(&MailKept::default().to_bytes()).is_some());
}
