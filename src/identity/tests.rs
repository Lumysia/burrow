use super::*;

fn entry(device: &Device, label: &str) -> DeviceEntry {
    DeviceEntry { device: device.public(), label: label.into(), added: 0 }
}

#[test]
fn a_list_holds_at_most_twelve_devices_with_short_labels_and_always_fits_a_message() {
    let identity = Identity::generate();
    let full: Vec<DeviceEntry> = (0..MAX_DEVICES).map(|_| entry(&Device::generate(), &"x".repeat(MAX_LABEL))).collect();
    let list = identity.list(full.clone());
    list.verify().unwrap();
    let wire = crate::messages::Wire::Lists(vec![list.clone()]).encode().unwrap();
    assert!(wire.len() <= crate::messages::MAX_MESSAGE, "{}", wire.len());
    let next = Identity::generate();
    let moved = next.list_after(None, list.keeper(), list.devices().to_vec());
    let wire = crate::messages::Wire::Rollover(Box::new((identity.roll_over(&next), moved))).encode().unwrap();
    assert!(wire.len() + 4096 <= crate::messages::MAX_MESSAGE, "a rollover with a full list fits too: {}", wire.len());
    let mut more = full.clone();
    more.push(entry(&Device::generate(), "one more"));
    assert_eq!(identity.list(more).verify(), Err(CryptoError::Malformed));
    let mut long = full;
    long[0].label = "x".repeat(MAX_LABEL + 1);
    assert_eq!(identity.list(long).verify(), Err(CryptoError::Malformed));
}

#[test]
fn a_recovery_phrase_gives_back_the_identity() {
    let identity = Identity::generate();
    let phrase = identity.recovery_phrase();
    assert_eq!(phrase.split(' ').count(), 24);
    let shouted = format!("  {}\n", phrase.to_uppercase().replace(' ', "   "));
    assert_eq!(Identity::from_recovery_phrase(&shouted).unwrap().id(), identity.id());
    let mut words: Vec<_> = phrase.split(' ').collect();
    words.swap(0, 23);
    if words[0] != words[23] {
        assert!(Identity::from_recovery_phrase(&words.join(" ")).is_none_or(|other| other.id() != identity.id()));
    }
    let known = Identity::from_root(&[7; 32]).recovery_phrase();
    let mut words: Vec<_> = known.split(' ').collect();
    words.swap(0, 1);
    assert!(Identity::from_recovery_phrase(&words.join(" ")).is_none(), "the checksum catches a swap");
}

#[test]
fn a_device_keeps_its_keys() {
    let device = Device::generate();
    assert_eq!(Device::from_bytes(&device.to_bytes()).unwrap().public(), device.public());
}

#[test]
fn a_device_list_is_signed_by_its_person() {
    let (identity, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let list = identity.list(vec![entry(&phone, "iPhone")]);
    list.verify().unwrap();
    let both = list.changed(&identity, |d| d.push(entry(&laptop, "Mac")));
    both.verify().unwrap();
    assert!(both.version() > list.version());
    assert!(both.find(&laptop.endpoint()).is_some());

    let mut forged = both.clone();
    forged.body.devices.remove(0);
    assert!(forged.verify().is_err());
    let stranger = Identity::generate().list(vec![entry(&phone, "iPhone")]);
    let mut claimed = stranger.clone();
    claimed.body.person = identity.id();
    assert!(claimed.verify().is_err(), "a list names the person whose key signed it");
}

#[test]
fn a_rollover_needs_both_keys() {
    let (old, new) = (Identity::generate(), Identity::generate());
    let rollover = old.roll_over(&new);
    rollover.verify().unwrap();
    assert_eq!((rollover.from(), rollover.to()), (old.id(), new.id()));
    let mut hijacked = rollover.clone();
    hijacked.body.new = Identity::generate().public();
    assert!(hijacked.verify().is_err());
}

#[test]
fn an_invite_gives_back_the_person_device_and_secret() {
    let (identity, device) = (Identity::generate(), Device::generate());
    let invite = Invite { person: identity.id(), device: device.endpoint(), ticket: [9; 32] };
    assert_eq!(Invite::read(&format!(" {}\n", invite.link("burrow-test"))), Some(invite));
    assert_eq!(Invite::read("burrow-test://friend/nope/nope/nope"), None);
    assert_eq!(PersonId::from_text(&identity.id().to_text()), Some(identity.id()));
    let code = identity.id().friend_code();
    assert!(code.len() == 19 && code.split('-').all(|g| g.len() == 4 && g.bytes().all(|b| b.is_ascii_alphanumeric())), "{code}");
    assert_eq!(crate::read_code(&code), Some(identity.id().code()));
    let typed = code.to_lowercase().replace('-', " ").replace('1', "l").replace('0', "o");
    assert_eq!(crate::read_code(&typed), Some(identity.id().code()), "{typed}");
    assert_eq!(crate::read_code(&code[..18]), None);
    assert_eq!(crate::read_code(&format!("{code}0")), None);
    assert_eq!(crate::read_code(&code.replace(|c: char| c.is_ascii_alphanumeric(), "U")), None);
}
