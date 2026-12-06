use std::collections::BTreeMap;

use super::entry::Person;
use super::*;
use crate::identity::{Device, DeviceEntry, DeviceList, Identity, Rollover};

struct Phone {
    device: Device,
    keys: GroupKeys,
    person: PersonId,
    group: Option<Group>,
    events: Vec<Event>,
}

struct Someone {
    identity: Identity,
    list: DeviceList,
    phones: Vec<Phone>,
}

impl Someone {
    fn new(devices: usize) -> Self {
        let identity = Identity::generate();
        let phones: Vec<Phone> = (0..devices)
            .map(|_| {
                let device = Device::generate();
                let keys = GroupKeys::new(&device);
                Phone { device, keys, person: identity.id(), group: None, events: Vec::new() }
            })
            .collect();
        let list = identity.list(phones.iter().map(|phone| entry(&phone.device)).collect());
        Self { identity, list, phones }
    }

    fn id(&self) -> PersonId {
        self.identity.id()
    }

    fn person(&self) -> Person {
        Person {
            list: self.list.clone(),
            bundles: self.phones.iter().map(|phone| (phone.device.endpoint(), phone.keys.bundle())).collect(),
        }
    }

    fn add_phone(&mut self) -> usize {
        let device = Device::generate();
        let keys = GroupKeys::new(&device);
        self.list = self.list.changed(&self.identity, |devices| devices.push(entry(&device)));
        self.phones.push(Phone { device, keys, person: self.identity.id(), group: None, events: Vec::new() });
        self.phones.len() - 1
    }

    fn drop_phone(&mut self, index: usize) {
        let endpoint = self.phones[index].device.endpoint();
        if self.list.keeper() == Some(endpoint) {
            let other = self.phones.iter().map(|phone| phone.device.endpoint()).find(|other| *other != endpoint).expect("another phone");
            self.list = self.list.handed_to(&self.identity, other);
        }
        self.list = self.list.changed(&self.identity, |devices| devices.retain(|entry| entry.device.endpoint != endpoint));
    }
}

fn entry(device: &Device) -> DeviceEntry {
    DeviceEntry { device: device.public(), label: "phone".into(), added: crate::now() }
}

fn now() -> u64 {
    crate::now()
}

impl Phone {
    fn act<T>(&mut self, run: impl FnOnce(&mut Group, &Device, &GroupKeys) -> T) -> T {
        let Phone { device, keys, group, .. } = self;
        run(group.as_mut().expect("in the group"), device, keys)
    }

    fn take(&mut self, entries: Vec<Entry>) {
        if self.group.is_none()
            && let Some(first) = entries.iter().find(|entry| entry.op().is_some_and(|op| op.seq == 1 && entry.body.deps.is_empty()))
        {
            self.group = Group::join(first, self.person, self.device.endpoint(), &self.keys);
        }
        if let Some(group) = self.group.as_mut() {
            let received = group.receive(entries, &self.keys, now());
            self.events.extend(received.events);
        }
    }

    fn texts(&self) -> Vec<String> {
        self.events
            .iter()
            .filter_map(|event| match event {
                Event::Data { payload: Payload::Message { text, .. }, .. } => Some(text.clone()),
                _ => None,
            })
            .collect()
    }

    fn say(&mut self, text: &str) -> Vec<Entry> {
        let payload = Payload::Message { text: text.into(), reply_to: None, attachments: Vec::new() };
        self.act(|group, device, keys| group.send(device, keys, &payload, now())).expect("sends").1
    }
}

fn sync(mut phones: Vec<&mut Phone>) {
    loop {
        let mut moved = false;
        for a in 0..phones.len() {
            for b in 0..phones.len() {
                let Some(from) = phones[a].group.as_ref() else { continue };
                if a == b || !from.devices().contains(&phones[b].device.endpoint()) {
                    continue;
                }
                let have = phones[b].group.as_ref().map_or_else(|| Have::new(from.id()), Group::have);
                let wanted = from.wanted(&have);
                let count = |phone: &Phone| phone.group.as_ref().map(|group| (group.ops.len(), group.data.len()));
                let before = count(phones[b]);
                phones[b].take(wanted);
                moved |= before != count(phones[b]);
            }
        }
        if !moved {
            break;
        }
    }
}

fn catch_up(from: &Phone, to: &mut Phone) {
    let group = from.group.as_ref().unwrap();
    let have = to.group.as_ref().map_or_else(|| Have::new(group.id()), Group::have);
    to.take(group.wanted(&have));
}

fn start(admin: &mut Someone, others: &[(&Someone, Role)]) {
    let me = admin.person();
    let members = others.iter().map(|(someone, role)| (someone.person(), *role)).collect();
    let phone = &mut admin.phones[0];
    let (group, _) = Group::create(&phone.device, &phone.keys, me, members, "Weekend hikes", now()).expect("creates");
    phone.group = Some(group);
}

fn every(people: Vec<&mut Someone>) -> Vec<&mut Phone> {
    people.into_iter().flat_map(|someone| someone.phones.iter_mut()).collect()
}

#[test]
fn several_people_on_several_devices_talk() {
    let mut ada = Someone::new(2);
    let mut bo = Someone::new(1);
    let mut cy = Someone::new(2);
    start(&mut ada, &[(&bo, Role::Member), (&cy, Role::Member)]);
    let entries = ada.phones[0].say("hello all");
    assert!(!entries.is_empty());
    sync(every(vec![&mut ada, &mut bo, &mut cy]));
    for phone in [&ada.phones[1], &bo.phones[0], &cy.phones[0], &cy.phones[1]] {
        assert_eq!(phone.texts(), vec!["hello all"]);
        assert!(phone.events.contains(&Event::Joined));
        assert_eq!(phone.group.as_ref().unwrap().name(), Some("Weekend hikes"));
    }
    cy.phones[1].say("hi from the laptop");
    bo.phones[0].say("hi");
    sync(every(vec![&mut ada, &mut bo, &mut cy]));
    let mut texts = ada.phones[0].texts();
    texts.sort();
    assert_eq!(texts, vec!["hi", "hi from the laptop"]);
    assert_eq!(cy.phones[0].texts().len(), 3);
    assert_eq!(ada.phones[0].group.as_ref().unwrap().members().len(), 3);
}

#[test]
fn a_member_who_was_offline_catches_up_from_anyone() {
    let mut ada = Someone::new(1);
    let mut bo = Someone::new(1);
    let mut cy = Someone::new(1);
    start(&mut ada, &[(&bo, Role::Member), (&cy, Role::Member)]);
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    ada.phones[0].say("are you coming");
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    bo.phones[0].say("yes");
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    assert_eq!(bo.phones[0].texts(), vec!["are you coming"]);
    sync(vec![&mut bo.phones[0], &mut cy.phones[0]]);
    let mut texts = cy.phones[0].texts();
    texts.sort();
    assert_eq!(texts, vec!["are you coming", "yes"]);
}

#[test]
fn a_removed_member_reads_nothing_new_and_cannot_send() {
    let mut ada = Someone::new(1);
    let mut bo = Someone::new(1);
    let mut cy = Someone::new(2);
    start(&mut ada, &[(&bo, Role::Member), (&cy, Role::Member)]);
    sync(every(vec![&mut ada, &mut bo, &mut cy]));
    let cy_id = cy.id();
    ada.phones[0].act(|group, device, keys| group.remove(device, keys, cy_id, now())).expect("removes");
    ada.phones[0].say("after cy left");
    for phone in &mut cy.phones {
        catch_up(&ada.phones[0], phone);
    }
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    assert_eq!(bo.phones[0].texts(), vec!["after cy left"]);
    for phone in &mut cy.phones {
        assert!(phone.texts().is_empty());
        assert!(phone.events.contains(&Event::Left));
        let payload = Payload::Message { text: "still here?".into(), reply_to: None, attachments: Vec::new() };
        assert_eq!(phone.act(|group, device, keys| group.send(device, keys, &payload, now())).unwrap_err(), GroupError::NotMember);
    }
    assert_eq!(bo.phones[0].group.as_ref().unwrap().members().len(), 2);
}

#[test]
fn concurrent_add_and_remove_converge_and_heal() {
    let mut ada = Someone::new(1);
    let mut bo = Someone::new(1);
    let mut cy = Someone::new(1);
    let mut dee = Someone::new(1);
    start(&mut ada, &[(&bo, Role::Admin), (&cy, Role::Member)]);
    sync(every(vec![&mut ada, &mut bo, &mut cy]));
    let dee_person = dee.person();
    ada.phones[0].act(|group, device, keys| group.add(device, keys, dee_person, Role::Member, now())).expect("adds");
    let cy_id = cy.id();
    bo.phones[0].act(|group, device, keys| group.remove(device, keys, cy_id, now())).expect("removes");
    sync(every(vec![&mut ada, &mut bo, &mut dee]));
    let ada_members: BTreeMap<PersonId, Role> =
        ada.phones[0].group.as_ref().unwrap().members().into_iter().map(|member| (member.person, member.role)).collect();
    let bo_members: BTreeMap<PersonId, Role> =
        bo.phones[0].group.as_ref().unwrap().members().into_iter().map(|member| (member.person, member.role)).collect();
    assert_eq!(ada_members, bo_members);
    assert!(ada_members.contains_key(&dee.id()) && !ada_members.contains_key(&cy.id()));
    dee.phones[0].say("thanks for adding me");
    sync(every(vec![&mut ada, &mut bo, &mut dee]));
    catch_up(&ada.phones[0], &mut cy.phones[0]);
    assert_eq!(ada.phones[0].texts(), vec!["thanks for adding me"]);
    assert_eq!(bo.phones[0].texts(), vec!["thanks for adding me"]);
    assert!(cy.phones[0].texts().is_empty());
}

#[test]
fn members_who_are_not_friends_reach_each_other_through_the_group() {
    let mut ada = Someone::new(1);
    let bo = Someone::new(1);
    let mut cy = Someone::new(1);
    start(&mut ada, &[(&bo, Role::Inviter)]);
    let mut bo = bo;
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    let cy_person = cy.person();
    assert_eq!(
        bo.phones[0].act(|group, device, keys| group.add(device, keys, cy_person.clone(), Role::Admin, now())).unwrap_err(),
        GroupError::NotAllowed
    );
    bo.phones[0].act(|group, device, keys| group.add(device, keys, cy_person, Role::Member, now())).expect("an inviter adds");
    sync(vec![&mut bo.phones[0], &mut cy.phones[0]]);
    cy.phones[0].say("hello, friend of bo");
    sync(every(vec![&mut ada, &mut bo, &mut cy]));
    assert_eq!(ada.phones[0].texts(), vec!["hello, friend of bo"]);
    assert_eq!(cy.phones[0].group.as_ref().unwrap().role(&cy.id()), Some(Role::Member));
    let dee = Someone::new(1);
    assert_eq!(
        cy.phones[0].act(|group, device, keys| group.add(device, keys, dee.person(), Role::Member, now())).unwrap_err(),
        GroupError::NotAllowed
    );
}

#[test]
fn a_new_device_joins_and_a_dropped_one_is_cut_off() {
    let mut ada = Someone::new(1);
    let mut bo = Someone::new(1);
    start(&mut ada, &[(&bo, Role::Member)]);
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    ada.phones[0].say("before the tablet");
    let tablet = bo.add_phone();
    let me = bo.person();
    bo.phones[0].act(|group, device, keys| group.update_devices(device, keys, me, now())).expect("updates");
    sync(every(vec![&mut ada, &mut bo]));
    assert_eq!(bo.phones[tablet].texts(), vec!["before the tablet"]);
    ada.phones[0].say("after the tablet");
    sync(every(vec![&mut ada, &mut bo]));
    assert_eq!(bo.phones[tablet].texts(), vec!["before the tablet", "after the tablet"]);
    bo.drop_phone(0);
    let me = Person { list: bo.list.clone(), bundles: vec![(bo.phones[tablet].device.endpoint(), bo.phones[tablet].keys.bundle())] };
    bo.phones[tablet].act(|group, device, keys| group.update_devices(device, keys, me, now())).expect("drops the phone");
    sync(vec![&mut ada.phones[0], &mut bo.phones[1]]);
    ada.phones[0].say("only the tablet now");
    sync(vec![&mut ada.phones[0], &mut bo.phones[1]]);
    catch_up(&ada.phones[0], &mut bo.phones[0]);
    assert_eq!(bo.phones[tablet].texts().last().map(String::as_str), Some("only the tablet now"));
    assert!(!bo.phones[0].texts().contains(&"only the tablet now".to_string()));
    assert!(bo.phones[0].events.contains(&Event::Left));
}

#[test]
fn leaving_rotates_before_the_next_message() {
    let mut ada = Someone::new(1);
    let mut bo = Someone::new(1);
    start(&mut ada, &[(&bo, Role::Member)]);
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    let bo_id = bo.id();
    bo.phones[0].act(|group, device, keys| group.remove(device, keys, bo_id, now())).expect("leaves");
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    let entries = ada.phones[0].say("just me now");
    assert_eq!(entries.len(), 2);
    catch_up(&ada.phones[0], &mut bo.phones[0]);
    assert!(bo.phones[0].texts().is_empty());
}

#[test]
fn readers_read_and_do_not_post_and_forged_entries_are_dropped() {
    let mut ada = Someone::new(1);
    let mut bo = Someone::new(1);
    start(&mut ada, &[(&bo, Role::Reader)]);
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    let payload = Payload::Message { text: "may I?".into(), reply_to: None, attachments: Vec::new() };
    assert_eq!(bo.phones[0].act(|group, device, keys| group.send(device, keys, &payload, now())).unwrap_err(), GroupError::NotAllowed);
    let mut entries = ada.phones[0].say("news");
    if let Content::Data(data) = &mut entries.last_mut().unwrap().body.content {
        data.ciphertext[40] ^= 1;
    }
    bo.phones[0].take(entries);
    assert!(bo.phones[0].texts().is_empty());
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    assert_eq!(bo.phones[0].texts(), vec!["news"]);
}

#[test]
fn a_group_survives_being_saved_and_loaded() {
    let mut ada = Someone::new(1);
    let mut bo = Someone::new(1);
    start(&mut ada, &[(&bo, Role::Member)]);
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    let saved = postcard::to_stdvec(bo.phones[0].group.as_ref().unwrap()).expect("saves");
    bo.phones[0].group = Some(postcard::from_bytes(&saved).expect("loads"));
    ada.phones[0].say("still there?");
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    bo.phones[0].say("yes");
    sync(vec![&mut ada.phones[0], &mut bo.phones[0]]);
    assert_eq!(bo.phones[0].texts(), vec!["still there?"]);
    assert_eq!(ada.phones[0].texts(), vec!["yes"]);
}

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
