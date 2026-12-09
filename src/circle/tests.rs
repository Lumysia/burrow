use super::*;
use crate::{Device, DeviceEntry, Identity};

fn entry(device: &Device) -> DeviceEntry {
    DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }
}

fn known(version: u64, byte: u8) -> Keyed {
    Keyed { version, count: 0, secret: [byte; 32] }
}

fn me(circle: &mut Circle) -> (Identity, DeviceList) {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![entry(&device)]);
    circle.set_own(Some(&list));
    (identity, list)
}

#[test]
fn a_newer_list_replaces_the_one_kept_and_an_older_one_does_not() {
    let (identity, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let both = identity.list(vec![entry(&phone), entry(&laptop)]);
    let mut circle = Circle::new();
    circle.add("Haru".into(), both.clone(), Keyed::fresh(0), Some(known(1, 1)), Some(known(1, 2)));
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
    circle.add("Haru".into(), first.clone(), Keyed::fresh(0), Some(known(1, 1)), Some(known(1, 2)));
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
    assert!(circle.tickets(now + 60).contains(&ticket));
    assert!(!circle.tickets(now).contains(&[0; 32]));
    assert!(!circle.tickets(now + TICKET_LIFE).contains(&ticket), "expired");
    assert_ne!(circle.ticket(now + TICKET_LIFE), ticket);

    let (identity, phone) = (Identity::generate(), Device::generate());
    circle.add("Haru".into(), identity.list(vec![entry(&phone)]), Keyed::fresh(0), Some(known(1, 1)), Some(known(1, 2)));
    let before = *circle.finding();
    circle.rotate_finding();
    assert_ne!(*circle.finding(), before);
    assert_eq!(circle.keys_for(&identity.id()).map(|k| k.0), Some(*circle.finding()), "the new finding secret goes to remaining friends");
}

#[test]
fn a_half_is_taken_only_up_to_the_list_it_was_verified_with_and_ties_go_to_the_larger_secret() {
    let mut circle = Circle::new();
    me(&mut circle);
    let (identity, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let both = identity.list(vec![entry(&phone), entry(&laptop)]);
    circle.add("Haru".into(), both.clone(), circle.half(), Some(known(1, 1)), Some(known(1, 2)));
    let id = identity.id();
    let first = circle.pair(&id).unwrap();
    circle.learn_keys(&id, known(50, 1), known(50, 9));
    circle.learn_keys(&id, known(2, 1), known(2, 9));
    assert_eq!(circle.pair(&id).unwrap(), first, "a half ahead of every list Haru signed is refused");

    let phone_only = both.changed(&identity, |d| d.retain(|e| e.device.endpoint == phone.endpoint()));
    assert_eq!(circle.see(&phone_only, &phone.public(), crate::now()), Seen::Updated);
    assert_eq!(circle.pair(&id).unwrap(), first, "Haru's half is Haru's to change");
    circle.learn_keys(&id, known(2, 1), known(2, 5));
    let second = circle.pair(&id).unwrap();
    assert_ne!(second, first);
    circle.learn_keys(&id, known(2, 1), known(2, 3));
    assert_eq!(circle.pair(&id).unwrap(), second, "of two halves at one version the larger secret wins");
    circle.learn_keys(&id, known(2, 1), known(2, 7));
    assert_ne!(circle.pair(&id).unwrap(), second);
    circle.learn_keys(&id, known(1, 1), known(1, 255));
    assert_eq!(circle.friend(&id).unwrap().theirs, Some(known(2, 7)), "an older half is ignored");

    let before = circle.keys_for(&id).unwrap();
    circle.rekey();
    assert!(circle.keys_for(&id).unwrap().1 > before.1, "a new half of mine goes out");
}

#[test]
fn a_device_removed_from_its_list_cannot_derive_the_pair_that_follows() {
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let both = sakura.list(vec![entry(&phone), entry(&laptop)]);
    let haru_list = haru.list(vec![entry(&tablet)]);
    let (mut keeper, mut friend) = (Circle::new(), Circle::new());
    keeper.set_own(Some(&both));
    friend.set_own(Some(&haru_list));
    let haru_half = friend.half();
    keeper.add("Haru".into(), haru_list.clone(), keeper.half(), Some(*friend.finding()), Some(haru_half));
    let sakura_half = keeper.friend(&haru.id()).unwrap().mine;
    friend.add("Sakura".into(), both.clone(), haru_half, Some(*keeper.finding()), Some(sakura_half));
    assert_eq!(keeper.pair(&haru.id()).unwrap(), friend.pair(&sakura.id()).unwrap());

    let planted = Keyed { version: both.version(), count: u64::MAX, secret: [255; 32] };
    friend.learn_keys(&sakura.id(), planted, Keyed { version: 50, ..planted });
    assert_eq!(friend.friend(&sakura.id()).unwrap().theirs, Some(sakura_half), "a far-future version is refused");
    friend.learn_keys(&sakura.id(), planted, planted);
    assert_eq!(friend.friend(&sakura.id()).unwrap().theirs, Some(planted), "while listed, the laptop can set the largest half");

    let phone_only = both.changed(&sakura, |d| d.retain(|e| e.device.endpoint == phone.endpoint()));
    keeper.set_own(Some(&phone_only));
    keeper.rekey();
    assert_eq!(friend.see(&phone_only, &phone.public(), crate::now()), Seen::Updated);
    let new_half = keeper.friend(&haru.id()).unwrap().mine;
    friend.learn_keys(&sakura.id(), *keeper.finding(), new_half);
    friend.learn_keys(&sakura.id(), planted, planted);
    let pair = friend.pair(&sakura.id()).unwrap();
    assert_eq!(pair, keeper.pair(&haru.id()).unwrap(), "they agree again");
    for guess in [planted, sakura_half] {
        assert_ne!(pair_of(&sakura.id(), &guess, &haru.id(), &haru_half), pair, "nothing the laptop held derives it");
    }
    assert_eq!(friend.friend(&sakura.id()).unwrap().finding, Some(*keeper.finding()));
}

#[test]
fn friends_follow_a_rollover_once() {
    let (old, new, phone) = (Identity::generate(), Identity::generate(), Device::generate());
    let list = old.list(vec![entry(&phone)]);
    let mut circle = Circle::new();
    circle.add("Haru".into(), list.clone(), Keyed::fresh(0), Some(known(1, 1)), Some(known(1, 2)));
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
    let (_, mine) = me(&mut phone);
    laptop.set_own(Some(&mine));
    phone.add("Haru".into(), haru.list(vec![entry(&tablet)]), Keyed::fresh(0), Some(known(1, 1)), Some(known(1, 2)));
    phone.rotate_finding();
    sync(&phone, &mut laptop);
    assert_eq!(laptop.friend(&haru.id()).map(|f| f.name.clone()), phone.friend(&haru.id()).map(|f| f.name.clone()));
    assert_eq!(laptop.friend(&haru.id()).map(|f| (f.mine, f.theirs)), phone.friend(&haru.id()).map(|f| (f.mine, f.theirs)));
    assert_ne!(laptop.pair(&haru.id()).unwrap(), [0; 32]);
    assert_eq!(laptop.finding(), phone.finding());

    laptop.add("Mio".into(), mio.list(vec![entry(&watch)]), laptop.half(), None, None);
    phone.remove(&haru.id());
    sync(&phone, &mut laptop);
    sync(&laptop, &mut phone);
    assert!(laptop.friend(&haru.id()).is_none(), "the removal reached the laptop");
    assert!(phone.friend(&haru.id()).is_none(), "and the laptop did not bring Haru back");
    assert!(phone.friend(&mio.id()).is_some(), "the laptop's new friend reached the phone");

    let before = laptop.friend(&mio.id()).unwrap().mine;
    laptop.rekey();
    sync(&laptop, &mut phone);
    let after = phone.friend(&mio.id()).unwrap().mine;
    assert!(after > before);
    sync(&phone, &mut laptop);
    assert_eq!(laptop.friend(&mio.id()).unwrap().mine, after, "taking keys from a sibling rotates nothing");
    assert_eq!(laptop.pair(&mio.id()), phone.pair(&mio.id()));
    laptop.learn_keys(&mio.id(), known(1, 1), known(1, 4));
    sync(&laptop, &mut phone);
    assert!(phone.pair(&mio.id()).is_some(), "a half that arrives on one device reaches the other");
    assert_eq!(laptop.pair(&mio.id()), phone.pair(&mio.id()), "and both derive the same key from it");

    phone.add("Haru again".into(), haru.list(vec![entry(&tablet)]), phone.half(), None, None);
    sync(&phone, &mut laptop);
    assert_eq!(laptop.friend(&haru.id()).map(|f| f.name.clone()), Some("Haru again".into()), "a later friendship outranks the removal");
}

#[test]
fn a_joining_device_takes_the_whole_snapshot_and_never_speaks_for_the_person() {
    let mut phone = Circle::new();
    let (_, mine) = me(&mut phone);
    let mut people = Vec::new();
    for n in 0..3u8 {
        let (person, device) = (Identity::generate(), Device::generate());
        phone.add(format!("Friend {n}"), person.list(vec![entry(&device)]), phone.half(), Some(known(1, 1)), Some(known(1, 2)));
        people.push(person.id());
    }
    let (gone, gone_device) = (Identity::generate(), Device::generate());
    phone.add("Gone".into(), gone.list(vec![entry(&gone_device)]), phone.half(), None, None);
    phone.remove(&gone.id());
    phone.queue_letter(&people[0], b"see you".to_vec(), crate::now());
    phone.push = vec![crate::PushTarget::Ntfy { url: "https://ntfy.example.org/mine".into() }];

    let mut laptop = Circle::joining(*phone.finding());
    laptop.set_own(Some(&mine));
    assert!(laptop.bonds_in_parts().is_empty() && laptop.snapshot().is_empty(), "a joining device speaks for nobody");
    let pages = phone.snapshot();
    assert_eq!(digest(&pages), digest(&phone.snapshot()), "the digest is stable");
    for page in &pages {
        assert!(postcard::to_stdvec(page).unwrap().len() + 1024 <= crate::messages::MAX_MESSAGE, "every page fits one message");
    }
    laptop.take_snapshot(pages, crate::now());
    assert!(!laptop.is_joining());
    for person in &people {
        assert_eq!(laptop.pair(person), phone.pair(person));
    }
    assert_eq!(laptop.removed_count(), 1, "tombstones come with it");
    assert!(laptop.outbox(&people[0]).is_empty() && laptop.push.is_empty(), "nothing of the phone's own comes along");
}

#[test]
fn the_same_bonds_twice_change_nothing() {
    let (old, new, phone_device) = (Identity::generate(), Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let moved = new.list(vec![entry(&phone_device)]);
    let mut phone = Circle::new();
    phone.set_own(Some(&moved));
    phone.add("Haru".into(), haru.list(vec![entry(&tablet)]), phone.half(), None, None);
    phone.start_rollover(old.roll_over(&new), moved.clone());
    let mut laptop = Circle::new();
    laptop.set_own(Some(&moved));
    sync(&phone, &mut laptop);
    let revision = laptop.revision();
    sync(&phone, &mut laptop);
    sync(&phone, &mut laptop);
    assert_eq!(laptop.revision(), revision, "a replay of unchanged state is not a change, so siblings do not resync in a loop");
}

#[test]
fn a_chain_of_rollovers_reaches_a_friend_on_the_first_identity() {
    let (a, b, c, phone) = (Identity::generate(), Identity::generate(), Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let (on_b, on_c) = (b.list(vec![entry(&phone)]), c.list(vec![entry(&phone)]));
    let mut keeper = Circle::new();
    keeper.set_own(Some(&on_c));
    keeper.add("Haru".into(), haru.list(vec![entry(&tablet)]), keeper.half(), None, None);
    keeper.start_rollover(a.roll_over(&b), on_b.clone());
    keeper.start_rollover(b.roll_over(&c), on_c.clone());
    let mut laptop = Circle::joining(*keeper.finding());
    laptop.set_own(Some(&on_c));
    sync(&keeper, &mut laptop);
    let sent = laptop.rollovers_for(&haru.id());
    assert_eq!(
        sent.iter().map(|(r, _)| (r.from(), r.to())).collect::<Vec<_>>(),
        vec![(a.id(), b.id()), (b.id(), c.id())],
        "the whole chain, in order"
    );
    assert!(laptop.rollovers_for(&Identity::generate().id()).is_empty(), "nothing for someone who is not a friend");

    let stray = Identity::generate();
    let mut other = keeper.clone();
    other.start_rollover(stray.roll_over(&Identity::generate()), on_b);
    sync(&other, &mut laptop);
    assert_eq!(laptop.rollovers_for(&haru.id()).len(), 2, "a rollover that does not lead here is dropped");
    laptop.rollover_followed(&haru.id(), &c.id());
    assert!(laptop.waiting_for_rollover().is_empty(), "following the last link follows the chain");
}

#[test]
fn an_ended_friendship_stays_ended_when_an_old_device_comes_back_much_later() {
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let mut phone = Circle::new();
    phone.add("Haru".into(), haru.list(vec![entry(&tablet)]), phone.half(), None, None);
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

#[test]
fn after_a_rollover_the_new_halves_belong_to_the_new_identity_and_are_taken() {
    let (old, new, phone) = (Identity::generate(), Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let first = old.list(vec![entry(&phone)]);
    let second = first.changed(&old, |d| d[0].label = "Old phone".into());
    let haru_list = haru.list(vec![entry(&tablet)]);
    let (mut mover, mut friend) = (Circle::new(), Circle::new());
    mover.set_own(Some(&second));
    friend.set_own(Some(&haru_list));
    let (haru_half, old_half) = (friend.half(), mover.half());
    mover.add("Haru".into(), haru_list.clone(), old_half, Some(*friend.finding()), Some(haru_half));
    friend.add("Sakura".into(), second.clone(), haru_half, Some(*mover.finding()), Some(old_half));

    let moved = new.list(vec![entry(&phone)]);
    let rollover = old.roll_over(&new);
    mover.set_own(Some(&moved));
    mover.fresh_keys();
    assert_eq!(friend.roll_over(&rollover, &moved, crate::now()), Ok(new.id()));
    let half = mover.friend(&haru.id()).unwrap().mine;
    assert_eq!(half.version, moved.version(), "made under the new identity's first list");
    friend.learn_keys(&new.id(), *mover.finding(), half);
    mover.learn_keys(&haru.id(), *friend.finding(), haru_half);
    assert!(friend.pair(&new.id()).is_some(), "Haru takes it");
    assert_eq!(friend.pair(&new.id()), mover.pair(&haru.id()));
    assert_ne!(friend.pair(&new.id()).unwrap(), pair_of(&old.id(), &old_half, &haru.id(), &haru_half));
}

#[test]
fn a_limited_invite_closes_after_its_uses_and_a_revocation_reaches_siblings() {
    let now = 1_000_000;
    let mut phone = Circle::new();
    let ticket = phone.new_ticket(Some(1), TICKET_LIFE, now);
    let (first, second) = (Identity::generate().id(), Identity::generate().id());
    assert!(phone.use_ticket(&ticket, first, now));
    assert!(phone.use_ticket(&ticket, first, now), "the same person asking again is the same use");
    assert!(!phone.use_ticket(&ticket, second, now));
    assert!(!phone.tickets(now).contains(&ticket), "a used-up invite is no longer published");

    let mut laptop = Circle::new();
    let open = phone.new_ticket(None, TICKET_LIFE, now);
    laptop.merge_tickets(phone.tickets.clone(), now);
    assert!(laptop.tickets(now).contains(&open));
    let stale = laptop.tickets.clone();
    assert!(phone.revoke_ticket(&invite_id(&open)));
    laptop.merge_tickets(phone.tickets.clone(), now);
    assert!(!laptop.tickets(now).contains(&open));
    phone.merge_tickets(stale, now);
    assert!(!phone.use_ticket(&open, second, now), "a sibling that has not heard of the revocation does not bring it back");
}

#[test]
fn the_newest_block_or_mute_wins_across_devices() {
    let now = 1_000_000;
    let someone = Identity::generate().id();
    let (mut phone, mut laptop) = (Circle::new(), Circle::new());
    assert!(phone.mark(someone, true, false, now));
    assert!(laptop.merge_marks(phone.all_marks(), now));
    assert!(laptop.blocked(&someone));
    assert!(laptop.mark(someone, false, true, now + 5));
    assert!(phone.merge_marks(laptop.all_marks(), now + 5));
    assert!(!laptop.merge_marks(phone.all_marks(), now + 5));
    assert!(!phone.blocked(&someone) && phone.muted(&someone));
}

#[test]
fn one_invite_cannot_fill_the_request_table() {
    let mut circle = Circle::new();
    me(&mut circle);
    let ask = |circle: &mut Circle, ticket: Option<[u8; 32]>| {
        let (identity, device) = (Identity::generate(), Device::generate());
        let list = identity.list(vec![entry(&device)]);
        let asked = requests::Asked { name: "Someone".into(), list, half: known(1, 1), recovery: None, reply: [0; 32], ticket };
        circle.asked_by(identity.id(), asked, 0)
    };
    let taken = (0..20).filter(|_| ask(&mut circle, Some([7; 32]))).count();
    assert_eq!(taken, 16);
    assert!(ask(&mut circle, Some([8; 32])), "another invite still gets through");
    assert!(ask(&mut circle, None), "a rejoin still gets through");
}

#[test]
fn a_circle_saved_before_device_names_still_reads_and_names_survive_a_save() {
    let mut circle = Circle::new();
    let (_, list) = me(&mut circle);
    let old = postcard::to_stdvec(&(2u16, &circle)).unwrap();
    assert_eq!(Circle::from_bytes(&old).unwrap().to_bytes(), circle.to_bytes());
    let device = list.devices()[0].device.endpoint;
    assert!(circle.name_device(device, "Kitchen tablet".into(), 10));
    assert!(!circle.name_device(device, "Kitchen tablet".into(), 11), "the same name is no change");
    assert_eq!(Circle::from_bytes(&circle.to_bytes()).unwrap().device_name(&device), Some("Kitchen tablet"));
    let names_only = postcard::to_stdvec(&(3u16, &circle, circle.names.clone())).unwrap();
    assert_eq!(Circle::from_bytes(&names_only).unwrap().device_name(&device), Some("Kitchen tablet"), "a circle saved before colors reads");
    assert!(circle.color_device(device, Some("#FFB7C5".into()), 12));
    assert_eq!(Circle::from_bytes(&circle.to_bytes()).unwrap().device_color(&device), Some("#FFB7C5"));
    let mut other = Circle::new();
    other.name_device(device, "Older".into(), 5);
    assert!(other.merge_names(circle.names(), 20));
    assert_eq!(other.device_name(&device), Some("Kitchen tablet"));
    assert!(!other.merge_names(vec![(device, Named { value: "Stale".into(), stamp: Stamp::after(1, None) })], 20), "an older name loses");
}

#[test]
fn a_friends_profile_is_kept_even_when_it_comes_before_the_friendship() {
    let haru = crate::Identity::generate().id();
    let mut phone = Circle::default();
    phone.note_profile(haru, "Haru 2".into(), None, Default::default(), 10);
    let mut laptop = Circle::default();
    assert!(laptop.merge_notes(phone.notes().clone(), 20));
    assert_eq!(laptop.notes().profiles.get(&haru).map(|p| p.name.as_str()), Some("Haru 2"));
}
