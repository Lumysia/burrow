use super::*;
use crate::{Device, Identity};

fn card(person: PersonId, device: &Device, code: &FriendCode, period: u64, name: &str) -> Card {
    let secret = device.endpoint_secret();
    let mut card = Card {
        version: 2,
        person: person.to_bytes(),
        device: secret.public(),
        ticket: [7; 32],
        name: name.into(),
        fields: [("test.animal".to_string(), "fox".to_string())].into(),
        signature: Vec::new(),
    };
    card.signature = secret.sign(&signed(code, period, &card)).to_bytes().to_vec();
    card
}

#[test]
fn a_card_holds_only_when_its_person_has_the_code_and_its_device_signed_every_word() {
    let (person, device) = (Identity::generate().id(), Device::generate());
    let code = person.code();
    let good = card(person, &device, &code, 5, "Bo");
    let found = read(&code, 5, &postcard::to_stdvec(&good).unwrap()).expect("a good card");
    assert_eq!((found.invite.person, found.name.as_str()), (person, "Bo"));
    assert!(read(&code, 6, &postcard::to_stdvec(&good).unwrap()).is_none(), "another day");
    let renamed = Card { name: "Bank".into(), ..card(person, &device, &code, 5, "Bo") };
    assert!(read(&code, 5, &postcard::to_stdvec(&renamed).unwrap()).is_none(), "a changed name");
    let stranger = Identity::generate().id();
    let theirs = card(stranger, &device, &code, 5, "Bo");
    assert!(read(&code, 5, &postcard::to_stdvec(&theirs).unwrap()).is_none(), "a person without that code");
}
