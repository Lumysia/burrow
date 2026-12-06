use super::*;
use crate::{Device, DeviceEntry, Identity};

fn entry(device: &Device) -> DeviceEntry {
    DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }
}

#[test]
fn a_newer_list_replaces_the_one_kept_and_an_older_one_does_not() {
    let (identity, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let both = identity.list(vec![entry(&phone), entry(&laptop)]);
    let mut circle = Circle::new();
    circle.add("Haru".into(), both.clone(), Some(Keyed::first(1, [1; 32])), [2; 32]);
    let now = crate::now();
    assert_eq!(circle.see(&both, &laptop.public(), now), Seen::Current);

    let phone_only = both.changed(&identity, |d| d.retain(|e| e.device.endpoint == phone.endpoint()));
    assert_eq!(circle.see(&phone_only, &phone.public(), now), Seen::Updated);
    let circle = Circle::from_bytes(&circle.to_bytes()).unwrap();
    let mut circle = circle;
    assert_eq!(circle.see(&both, &laptop.public(), now), Seen::Stale, "the removed laptop, after a restart");
    assert_eq!(circle.see(&both, &phone.public(), now), Seen::Current, "the phone with an old list");
}

#[test]
fn a_list_from_far_ahead_or_off_the_chain_is_refused() {
    let (identity, phone) = (Identity::generate(), Device::generate());
    let first = identity.list(vec![entry(&phone)]);
    let second = first.changed(&identity, |_| {});
    let now = crate::now();
    assert!(second.follows(&first, now));
    assert!(!second.follows(&first, now - 2 * crate::identity::SKEW), "issued in the future");
    let stray = identity.list(vec![entry(&phone)]).changed(&identity, |_| {});
    assert!(!stray.follows(&first, now), "version 2 that does not name version 1");
}

#[test]
fn a_jump_is_taken_only_with_every_list_between() {
    let (identity, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let first = identity.list(vec![entry(&phone)]);
    let second = first.changed(&identity, |d| d.push(entry(&laptop)));
    let third = second.changed(&identity, |d| d.retain(|e| e.device.endpoint == phone.endpoint()));
    let mut circle = Circle::new();
    circle.add("Haru".into(), first.clone(), Some(Keyed::first(1, [1; 32])), [2; 32]);
    let now = crate::now();
    assert_eq!(circle.see(&third, &phone.public(), now), Seen::Gap(1));
    let forged = identity.list(vec![entry(&phone), entry(&laptop)]).changed(&identity, |_| {}).changed(&identity, |_| {});
    assert!(!circle.extend(&forged, &[], now), "version 3 with no link to version 1");
    assert!(!circle.extend(&third, &[], now), "the list between is missing");
    assert!(circle.extend(&third, &[second], now));
    assert_eq!(circle.friend(&identity.id()).map(|f| f.list.clone()), Some(third));
}

#[test]
fn tickets_expire_and_a_rotation_must_be_told() {
    let mut circle = Circle::new();
    let now = crate::now();
    let ticket = circle.ticket(now);
    assert_eq!(circle.ticket(now + 60), ticket, "one ticket at a time");
    assert!(circle.valid_ticket(&ticket, now + 60));
    assert!(!circle.valid_ticket(&[0; 32], now));
    assert!(!circle.valid_ticket(&ticket, now + TICKET_LIFE), "expired");
    assert_ne!(circle.ticket(now + TICKET_LIFE), ticket);

    let (identity, phone) = (Identity::generate(), Device::generate());
    circle.add("Haru".into(), identity.list(vec![entry(&phone)]), Some(Keyed::first(1, [1; 32])), [2; 32]);
    let keys = circle.keys_for(&identity.id()).unwrap();
    circle.told(&identity.id(), keys);
    assert!(circle.keys_for(&identity.id()).is_none());
    let before = *circle.finding();
    circle.rotate_finding();
    assert_ne!(*circle.finding(), before);
    assert!(circle.keys_for(&identity.id()).is_some(), "the new finding secret goes to remaining friends");
}

#[test]
fn a_dropped_device_rotates_the_pair_and_rotations_meet_on_the_larger() {
    let (identity, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let both = identity.list(vec![entry(&phone), entry(&laptop)]);
    let mut circle = Circle::new();
    circle.add("Haru".into(), both.clone(), Some(Keyed::first(1, [1; 32])), [2; 32]);
    let id = identity.id();
    let first = circle.friend(&id).unwrap().pair;
    let renamed = both.changed(&identity, |d| d[0].label = "Old phone".into());
    assert_eq!(circle.see(&renamed, &phone.public(), crate::now()), Seen::Updated);
    assert_eq!(circle.friend(&id).unwrap().pair, first, "nothing left the list");
    let phone_only = renamed.changed(&identity, |d| d.retain(|e| e.device.endpoint == phone.endpoint()));
    assert_eq!(circle.see(&phone_only, &phone.public(), crate::now()), Seen::Updated);
    let rotated = circle.friend(&id).unwrap().pair;
    assert_eq!((rotated.lists, rotated.count), (phone_only.version(), 0));
    assert_ne!(rotated.secret, first.secret);

    let theirs = first.next(phone_only.version());
    circle.learn_keys(&id, Keyed::first(1, [1; 32]), theirs);
    assert_eq!(circle.friend(&id).unwrap().pair, rotated.max(theirs), "both sides end on the same pair");
    let keys = circle.keys_for(&id).unwrap();
    circle.told(&id, keys);
    circle.learn_keys(&id, Keyed::first(1, [1; 32]), first);
    assert!(circle.keys_for(&id).is_some(), "a friend who is behind is told again");
    let finding = Keyed { lists: 2, count: 1, secret: [9; 32] };
    circle.learn_keys(&id, finding, first);
    circle.learn_keys(&id, Keyed::first(1, [1; 32]), first);
    assert_eq!(circle.friend(&id).unwrap().finding, Some(finding), "an older finding secret is ignored");
}

#[test]
fn a_device_that_pushes_the_largest_counter_loses_once_it_is_removed() {
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let both = sakura.list(vec![entry(&phone), entry(&laptop)]);
    let haru_list = haru.list(vec![entry(&tablet)]);
    let (mut keeper, mut friend) = (Circle::new(), Circle::new());
    keeper.set_own(both.version());
    friend.set_own(haru_list.version());
    keeper.add("Haru".into(), haru_list.clone(), Some(Keyed::first(1, [1; 32])), [2; 32]);
    friend.add("Sakura".into(), both.clone(), Some(*keeper.finding()), [2; 32]);

    let planted = Keyed { lists: both.version() + haru_list.version(), count: u64::MAX, secret: [6; 32] };
    let planted_finding = Keyed { lists: both.version(), count: u64::MAX, secret: [6; 32] };
    let beyond = Keyed { lists: 50, count: 0, secret: [5; 32] };
    friend.learn_keys(&sakura.id(), beyond, beyond);
    assert!(
        friend.friend(&sakura.id()).is_some_and(|f| f.pair.secret != [5; 32] && f.finding.is_some_and(|k| k.secret != [5; 32])),
        "no list says 50"
    );
    friend.learn_keys(&sakura.id(), planted_finding, planted);
    keeper.learn_keys(&haru.id(), Keyed::first(1, [1; 32]), planted);
    assert_eq!(friend.friend(&sakura.id()).unwrap().pair.secret, [6; 32], "a listed device can do this");

    let phone_only = both.changed(&sakura, |d| d.retain(|e| e.device.endpoint == phone.endpoint()));
    keeper.set_own(phone_only.version());
    keeper.rekey();
    assert_eq!(friend.see(&phone_only, &phone.public(), crate::now()), Seen::Updated);
    friend.learn_keys(&sakura.id(), *keeper.finding(), keeper.friend(&haru.id()).unwrap().pair);
    keeper.learn_keys(&haru.id(), Keyed::first(1, [1; 32]), friend.friend(&sakura.id()).unwrap().pair);
    let (theirs, mine) = (friend.friend(&sakura.id()).unwrap(), keeper.friend(&haru.id()).unwrap());
    assert_eq!(theirs.pair, mine.pair, "they agree again");
    assert_ne!(theirs.pair.secret, [6; 32], "on a pair the removed laptop never saw");
    assert_eq!(theirs.finding, Some(*keeper.finding()));
    assert_ne!(keeper.finding().secret, [6; 32]);
}

#[test]
fn friends_follow_a_rollover_once() {
    let (old, new, phone) = (Identity::generate(), Identity::generate(), Device::generate());
    let list = old.list(vec![entry(&phone)]);
    let mut circle = Circle::new();
    circle.add("Haru".into(), list.clone(), Some(Keyed::first(1, [1; 32])), [2; 32]);
    let now = crate::now();
    let new_list = new.list(vec![entry(&phone)]);
    let rollover = old.roll_over(&new);
    assert_eq!(circle.roll_over(&rollover, &new_list, now), Ok(new.id()));
    assert_eq!(circle.friend(&new.id()).map(|f| f.name.as_str()), Some("Haru"));
    assert_eq!(circle.see(&list, &phone.public(), now), Seen::Stale, "the old key's lists are dead");

    let thief = Identity::generate();
    let hijack = old.roll_over(&thief);
    assert!(circle.roll_over(&hijack, &thief.list(vec![entry(&phone)]), now).is_err(), "the first rollover won");
}

fn sync(from: &Circle, to: &mut Circle) {
    for part in from.bonds_in_parts() {
        let wanted = to.merge_bonds(part, crate::now());
        to.merge_bonded(from.bonded(&wanted), crate::now());
    }
}

#[test]
fn own_devices_share_friendships_removals_and_keys() {
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let (mio, watch) = (Identity::generate(), Device::generate());
    let mut phone = Circle::new();
    let mut laptop = Circle::new();
    phone.add("Haru".into(), haru.list(vec![entry(&tablet)]), Some(Keyed::first(1, [1; 32])), [2; 32]);
    phone.rotate_finding();
    sync(&phone, &mut laptop);
    assert_eq!(laptop.friend(&haru.id()).map(|f| (f.name.clone(), f.pair)), phone.friend(&haru.id()).map(|f| (f.name.clone(), f.pair)));
    assert_eq!(laptop.finding(), phone.finding());

    laptop.add("Mio".into(), mio.list(vec![entry(&watch)]), None, [3; 32]);
    phone.remove(&haru.id());
    sync(&phone, &mut laptop);
    sync(&laptop, &mut phone);
    assert!(laptop.friend(&haru.id()).is_none(), "the removal reached the laptop");
    assert!(phone.friend(&haru.id()).is_none(), "and the laptop did not bring Haru back");
    assert!(phone.friend(&mio.id()).is_some(), "the laptop's new friend reached the phone");

    let before = laptop.friend(&mio.id()).unwrap().pair;
    laptop.rekey();
    sync(&laptop, &mut phone);
    let after = phone.friend(&mio.id()).unwrap().pair;
    assert!(after > before);
    sync(&phone, &mut laptop);
    assert_eq!(laptop.friend(&mio.id()).unwrap().pair, after, "taking keys from a sibling rotates nothing");

    phone.add("Haru again".into(), haru.list(vec![entry(&tablet)]), None, [4; 32]);
    sync(&phone, &mut laptop);
    assert_eq!(laptop.friend(&haru.id()).map(|f| f.name.clone()), Some("Haru again".into()), "a later friendship outranks the removal");
}

#[test]
fn a_new_device_gets_the_friendships_but_nothing_of_this_device() {
    let (identity, phone) = (Identity::generate(), Device::generate());
    let mut circle = Circle::new();
    circle.add("Haru".into(), identity.list(vec![entry(&phone)]), Some(Keyed::first(1, [1; 32])), [2; 32]);
    circle.queue_letter(&identity.id(), b"see you".to_vec(), crate::now());
    circle.push = vec![crate::PushTarget::Ntfy { url: "https://ntfy.example.org/mine".into() }];
    circle.set_push(&identity.id(), phone.endpoint(), vec![crate::PushTarget::Ntfy { url: "https://ntfy.example.org/theirs".into() }]);
    let fresh = circle.for_new_device();
    let friend = fresh.friend(&identity.id()).unwrap();
    assert_eq!(
        (friend.pair, friend.finding),
        (circle.friend(&identity.id()).unwrap().pair, circle.friend(&identity.id()).unwrap().finding)
    );
    assert!(fresh.outbox(&identity.id()).is_empty() && fresh.push.is_empty() && friend.push.is_empty());
    assert_eq!(fresh.finding(), circle.finding());
}

#[test]
fn an_ended_friendship_stays_ended_when_an_old_device_comes_back_much_later() {
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let mut phone = Circle::new();
    phone.add("Haru".into(), haru.list(vec![entry(&tablet)]), None, [2; 32]);
    let old_laptop = phone.clone();
    phone.remove(&haru.id());
    let later = crate::now() + 200 * 24 * 60 * 60;
    for part in old_laptop.bonds_in_parts() {
        let wanted = phone.merge_bonds(part, later);
        phone.merge_bonded(old_laptop.bonded(&wanted), later);
    }
    assert!(phone.friend(&haru.id()).is_none(), "the old laptop does not bring Haru back");
    let mut laptop = old_laptop;
    for part in phone.bonds_in_parts() {
        laptop.merge_bonds(part, later);
    }
    assert!(laptop.friend(&haru.id()).is_none(), "and lets Haru go itself");
}

#[test]
fn many_tombstones_and_moves_are_split_under_the_message_budget() {
    let mut circle = Circle::new();
    for n in 0..3000u32 {
        let mut bytes = [0u8; 32];
        bytes[..4].copy_from_slice(&n.to_be_bytes());
        let person = Identity::from_root(&bytes).id();
        circle.removed.insert(person, Stamp::after(crate::now(), None));
        circle.moved.insert(person, person);
    }
    let parts = circle.bonds_in_parts();
    assert!(parts.len() > 1);
    for part in parts {
        let encoded = crate::messages::Wire::Bonds(Box::new(part)).encode().unwrap();
        assert!(encoded.len() <= crate::messages::MAX_MESSAGE, "{}", encoded.len());
    }
}
