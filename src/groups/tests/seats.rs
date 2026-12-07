use super::*;

fn moved_to(someone: &Someone, phones: &[&Phone]) -> (Identity, Vec<(Rollover, DeviceList)>, Person) {
    let next = Identity::generate();
    let list = next.list(phones.iter().map(|phone| entry(&phone.device)).collect());
    let chain = vec![(someone.identity.roll_over(&next), list.clone())];
    let bundles = phones.iter().map(|phone| (phone.device.endpoint(), phone.keys.bundle())).collect();
    (next, chain, Person { list, bundles })
}

fn new_phone(person: PersonId) -> Phone {
    let device = Device::generate();
    let keys = GroupKeys::new(&device);
    Phone { device, keys, person, group: None, events: Vec::new() }
}

#[test]
fn a_removed_member_cannot_post_past_what_the_remover_had_seen() {
    let mut ada = Someone::new(1);
    let mut bo = Someone::new(1);
    let mut cy = Someone::new(1);
    start(&mut ada, &[(&bo, Role::Member), (&cy, Role::Member)]);
    sync(every(vec![&mut ada, &mut bo, &mut cy]));
    let early = cy.phones[0].say("before the removal");
    ada.phones[0].take(early);
    let unseen = cy.phones[0].say("in flight");
    let cy_id = cy.id();
    ada.phones[0].act(|group, device, keys| group.remove(device, keys, cy_id, now())).expect("removes");
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    let forged = cy.phones[0].say("forged after removal");
    let renamed = cy.phones[0]
        .act(|group, device, keys| group.send(device, keys, &Payload::Info { name: "taken".into() }, now()))
        .expect("cy has not seen the removal")
        .1;
    bo.phones[0].take([unseen, forged, renamed].concat());
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    assert_eq!(bo.phones[0].texts(), vec!["before the removal"]);
    assert_eq!(ada.phones[0].texts(), vec!["before the removal"]);
    assert_eq!(bo.phones[0].group.as_ref().unwrap().name(), Some("Weekend hikes"));
    let cy_person = cy.person();
    ada.phones[0].act(|group, device, keys| group.add(device, keys, cy_person, Role::Member, now())).expect("adds cy back");
    catch_up(&ada.phones[0], &mut cy.phones[0]);
    cy.phones[0].say("back again");
    sync(every(vec![&mut ada, &mut bo, &mut cy]));
    assert_eq!(bo.phones[0].texts(), vec!["before the removal", "back again"]);
}

#[test]
fn a_rollover_moves_the_seat_and_the_old_root_cannot_keep_it() {
    let mut ada = Someone::new(1);
    let mut bo = Someone::new(2);
    start(&mut ada, &[(&bo, Role::Inviter)]);
    sync(every(vec![&mut ada, &mut bo]));
    let (next, chain, person) = moved_to(&bo, &[&bo.phones[0]]);
    let kept = bo.phones[0].device.endpoint();
    let stolen = bo.list.handed_to(&bo.identity, bo.phones[1].device.endpoint());
    let stolen = stolen.changed(&bo.identity, |devices| devices.retain(|entry| entry.device.endpoint != kept));
    let stolen = Person { list: stolen, bundles: vec![(bo.phones[1].device.endpoint(), bo.phones[1].keys.bundle())] };
    let thief = bo.phones[1].act(|group, device, keys| group.update_devices(device, keys, stolen, now())).expect("the old root signs");
    let moved = bo.phones[0].act(|group, device, keys| group.move_seat(device, keys, chain, person, now())).expect("moves");
    ada.phones[0].take([thief, moved].concat());
    let group = ada.phones[0].group.as_ref().unwrap();
    assert_eq!(group.role(&next.id()), Some(Role::Inviter));
    assert_eq!(group.role(&bo.id()), None);
    assert_eq!(group.list(&next.id()).map(|list| list.person()), Some(next.id()));
    assert!(!group.devices().contains(&bo.phones[1].device.endpoint()));
    ada.phones[0].say("after the move");
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    catch_up(&ada.phones[0], &mut bo.phones[1]);
    assert_eq!(bo.phones[0].texts(), vec!["after the move"]);
    assert!(bo.phones[1].texts().is_empty());
    bo.phones[0].say("still me");
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    assert_eq!(ada.phones[0].texts(), vec!["still me"]);
}

#[test]
fn a_friend_moves_a_recovered_person_into_their_seat() {
    let mut ada = Someone::new(1);
    let mut bo = Someone::new(1);
    start(&mut ada, &[(&bo, Role::Member)]);
    sync(every(vec![&mut ada, &mut bo]));
    ada.phones[0].say("before the loss");
    let mut found = new_phone(bo.id());
    let (next, chain, person) = moved_to(&bo, &[&found]);
    found.person = next.id();
    ada.phones[0].act(|group, device, keys| group.move_seat(device, keys, chain, person, now())).expect("a friend moves bo");
    ada.phones[0].say("welcome back");
    catch_up(&ada.phones[0], &mut found);
    catch_up(&ada.phones[0], &mut bo.phones[0]);
    assert!(found.events.contains(&Event::Joined));
    assert_eq!(found.texts().last().map(String::as_str), Some("welcome back"));
    assert!(!bo.phones[0].texts().contains(&"welcome back".to_string()));
    found.say("thanks");
    sync(vec![&mut ada.phones[0], &mut found]);
    assert_eq!(ada.phones[0].texts(), vec!["thanks"]);
    assert_eq!(found.group.as_ref().unwrap().role(&next.id()), Some(Role::Member));
}

#[test]
fn two_rollovers_from_one_root_empty_the_seat_in_either_order() {
    let mut ada = Someone::new(1);
    let bo = Someone::new(1);
    let mut cy = Someone::new(1);
    start(&mut ada, &[(&bo, Role::Member), (&cy, Role::Admin)]);
    let mut bo = bo;
    sync(every(vec![&mut ada, &mut bo, &mut cy]));
    let (one, two) = (new_phone(bo.id()), new_phone(bo.id()));
    let (_, chain, person) = moved_to(&bo, &[&one]);
    let first = ada.phones[0].act(|group, device, keys| group.move_seat(device, keys, chain, person, now())).expect("moves");
    let (_, chain, person) = moved_to(&bo, &[&two]);
    let second = cy.phones[0].act(|group, device, keys| group.move_seat(device, keys, chain, person, now())).expect("moves");
    ada.phones[0].take(second);
    cy.phones[0].take(first);
    let (a, c) = (ada.phones[0].group.as_ref().unwrap(), cy.phones[0].group.as_ref().unwrap());
    let mut devices = a.devices();
    devices.sort();
    let mut theirs = c.devices();
    theirs.sort();
    assert_eq!(devices, theirs);
    assert_eq!(devices.len(), 2);
    assert_eq!(a.members().len(), 2);
    for phone in [&ada.phones[0], &cy.phones[0]] {
        assert!(phone.events.contains(&Event::Emptied { person: bo.id() }));
    }
    for phone in [&one, &two] {
        assert!(!devices.contains(&phone.device.endpoint()));
    }
}

#[test]
fn entries_from_the_future_wait_for_their_time() {
    let mut ada = Someone::new(1);
    let mut bo = Someone::new(1);
    start(&mut ada, &[(&bo, Role::Member)]);
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    let later = now() + 2 * crate::identity::SKEW;
    let payload = Payload::Info { name: "mine forever".into() };
    let entries: Vec<Entry> = ada.phones[0]
        .act(|group, device, keys| group.send(device, keys, &payload, now()))
        .expect("sends")
        .1
        .into_iter()
        .map(|mut entry| {
            entry.body.sent = later;
            Entry::sign(&ada.phones[0].device, entry.body)
        })
        .collect();
    bo.phones[0].take(entries.clone());
    assert_eq!(bo.phones[0].group.as_ref().unwrap().name(), Some("Weekend hikes"));
    let Phone { keys, group, .. } = &mut bo.phones[0];
    let group = group.as_mut().unwrap();
    group.receive(entries, keys, later);
    assert_eq!(group.name(), Some("mine forever"));
    group.receive(Vec::new(), keys, u64::MAX);
}

fn removed_from_three() -> (Someone, Someone, Someone) {
    let mut ada = Someone::new(1);
    let mut bo = Someone::new(1);
    let mut cy = Someone::new(1);
    start(&mut ada, &[(&bo, Role::Member), (&cy, Role::Member)]);
    sync(every(vec![&mut ada, &mut bo, &mut cy]));
    (ada, bo, cy)
}

fn refused_rotate(cy: &Someone, deps: Vec<OpId>) -> Entry {
    let body = entry::Body {
        version: entry::VERSION,
        group: cy.phones[0].group.as_ref().unwrap().id(),
        author: cy.id(),
        device: cy.phones[0].device.endpoint(),
        sent: now(),
        deps,
        content: Content::Op(Box::new(entry::Op { seq: 1, change: Change::Rotate, secret: None, shared: Vec::new(), direct: Vec::new() })),
    };
    Entry::sign(&cy.phones[0].device, body)
}

fn crafted(cy: &mut Someone, text: &str, edit: impl FnOnce(&mut entry::Body)) -> Entry {
    let mut data = cy.phones[0].say(text).pop().unwrap();
    edit(&mut data.body);
    Entry::sign(&cy.phones[0].device, data.body)
}

fn with_data(edit: impl FnOnce(&mut entry::Data)) -> impl FnOnce(&mut entry::Body) {
    move |body| {
        if let Content::Data(data) = &mut body.content {
            edit(data);
        }
    }
}

#[test]
fn a_refused_operation_does_not_carry_a_removed_member_past_the_cut() {
    for through_deps in [false, true] {
        let (mut ada, mut bo, mut cy) = removed_from_three();
        let cy_id = cy.id();
        let removal = ada.phones[0].act(|group, device, keys| group.remove(device, keys, cy_id, now())).expect("removes");
        sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
        let refused = refused_rotate(&cy, vec![removal[0].op_id().unwrap()]);
        let refused_id = refused.op_id().unwrap();
        let data = if through_deps {
            crafted(&mut cy, "after the removal", |body| body.deps.push(refused_id))
        } else {
            crafted(&mut cy, "after the removal", with_data(|data| data.after = 1))
        };
        bo.phones[0].take(vec![refused, data]);
        assert!(bo.phones[0].texts().is_empty());
    }
}

#[test]
fn numbers_skipped_before_a_removal_cannot_be_filled_after_it() {
    let (mut ada, mut bo, mut cy) = removed_from_three();
    let early = crafted(&mut cy, "reserving", with_data(|data| data.number = 100));
    ada.phones[0].take(vec![early]);
    let cy_id = cy.id();
    ada.phones[0].act(|group, device, keys| group.remove(device, keys, cy_id, now())).expect("removes");
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    let late = crafted(&mut cy, "after the removal", with_data(|data| data.number = 50));
    bo.phones[0].take(vec![late]);
    assert!(!bo.phones[0].texts().contains(&"after the removal".to_string()));
}
