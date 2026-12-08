use super::*;
use crate::Identity;

fn person() -> (Identity, Device) {
    (Identity::generate(), Device::generate())
}

#[test]
fn only_the_named_devices_open_an_item_and_the_sender_is_checked() {
    let ((sakura, phone), (haru, tablet), (_, stranger)) = (person(), person(), person());
    let item = Item::seal(
        &phone,
        Draft { from: sakura.id(), to: haru.id(), sent: 7, kind: 1, content: b"hello" },
        &[tablet.public(), phone.public()],
    )
    .unwrap();
    let bytes = postcard::to_stdvec(&item).unwrap();
    let item: Item = crate::strict(&bytes).unwrap();

    let known = |p: &PersonId, e: &EndpointId| (*p == sakura.id() && *e == phone.endpoint()).then(|| phone.public());
    let opened = item.open(&tablet, &[], known).unwrap();
    assert_eq!(
        (opened.from, opened.to, opened.sent, opened.kind, opened.content.as_slice()),
        (sakura.id(), haru.id(), 7, 1, &b"hello"[..])
    );
    assert_eq!(item.open(&phone, &[], known).unwrap().id, item.id, "the sender's own devices read it too");
    assert_eq!(item.open(&stranger, &[], known), Err(CryptoError::Open));
    assert_eq!(item.open(&tablet, &[], |_, _| Some(stranger.public())), Err(CryptoError::Signature), "a forged sender fails");
}

#[test]
fn an_item_for_many_devices_is_kept_once_until_the_last_one_takes_it() {
    let (sakura, phone) = person();
    let devices: Vec<Device> = (0..5).map(|_| Device::generate()).collect();
    let publics: Vec<DevicePublic> = devices.iter().map(Device::public).collect();
    let draft = Draft { from: sakura.id(), to: sakura.id(), sent: 7, kind: 1, content: b"hello" };
    let item = Item::seal(&phone, draft, &publics).unwrap();
    let size = postcard::to_stdvec(&item).unwrap().len();
    let (mut queue, now) = (ItemQueue::default(), crate::now());
    for device in &devices {
        queue.put(device.endpoint(), item.clone(), now);
    }
    let kept = postcard::to_stdvec(&queue).unwrap().len();
    assert!(kept < size + 512, "one copy for five devices: {kept} bytes for a {size}-byte item");
    assert_eq!(queue.waiting_for(&devices[4].endpoint(), now), vec![item.clone()]);
    for device in &devices[..4] {
        queue.delivered(&device.endpoint(), &item.id);
    }
    assert_eq!(queue.waiting_for(&devices[4].endpoint(), now), vec![item.clone()], "still held for the last device");
    queue.delivered(&devices[4].endpoint(), &item.id);
    assert!(queue.items.is_empty() && !queue.anywhere(&item.id), "gone once every device took it");
}

#[test]
fn a_taken_item_is_pending_until_confirmed_and_pending_ones_are_never_dropped() {
    let (mut queue, now) = (ItemQueue::default(), crate::now());
    let (phone, tablet) = (Device::generate().endpoint(), Device::generate().endpoint());
    assert_eq!(queue.take([1; 16], now, Some(phone), now), Taken::New);
    assert!(!queue.confirmed(&[1; 16]), "taken in one step, and not kept yet");
    assert_eq!(queue.take([1; 16], now, Some(tablet), now), Taken::Again);
    assert_eq!(queue.confirm(&[[1; 16]]), {
        let mut both = vec![phone, tablet];
        both.sort();
        both
    });
    assert_eq!(queue.take([1; 16], now, Some(phone), now), Taken::Kept);

    let mut full = ItemQueue::default();
    for n in 0..HEARD_ITEMS as u32 {
        let mut id = [0; 16];
        id[..4].copy_from_slice(&n.to_be_bytes());
        assert_eq!(full.take(id, now, None, now), Taken::New);
    }
    assert_eq!(full.take([9; 16], now, None, now), Taken::Full, "refused, so the sender keeps it");
    assert!(full.received.values().all(|r| matches!(r, Received::Pending { .. })), "no pending id was dropped or acknowledged");
    let first = [0; 16];
    full.confirm(&[first]);
    assert_eq!(full.take([9; 16], now, None, now), Taken::New, "a kept id makes room");
    assert!(!full.heard(&first));
}

#[test]
fn an_item_that_would_not_fit_one_message_is_refused_when_sealed() {
    let ((sakura, phone), (haru, _)) = (person(), person());
    let devices: Vec<DevicePublic> = (0..MAX_WRAPS).map(|_| Device::generate().public()).collect();
    let draft = |content| Draft { from: sakura.id(), to: haru.id(), sent: 7, kind: 1, content };
    assert_eq!(Item::seal(&phone, draft(b"hi"), &devices).err(), Some(CryptoError::Malformed), "64 wraps do not fit");
    let item = Item::seal(&phone, draft(&[1; 8 * 1024]), &devices[..16]).unwrap();
    let wire = crate::messages::Wire::Hold { tag: [0; 32], item: Box::new(item), blobs: vec![([0; 32], u64::MAX); 16] };
    assert!(wire.encode().unwrap().len() <= crate::messages::MAX_MESSAGE, "even handed over with every attachment");
}

#[test]
fn a_changed_audience_or_body_does_not_open() {
    let ((sakura, phone), (haru, tablet), (_, other)) = (person(), person(), person());
    let known = |_: &PersonId, _: &EndpointId| Some(phone.public());
    let item = Item::seal(&phone, Draft { from: sakura.id(), to: haru.id(), sent: 1, kind: 1, content: b"x" }, &[tablet.public()]).unwrap();
    let mut widened = item.clone();
    let extra = Item::seal(&phone, Draft { from: sakura.id(), to: haru.id(), sent: 1, kind: 1, content: b"x" }, &[other.public()]).unwrap();
    widened.wraps.extend(extra.wraps);
    assert!(widened.open(&tablet, &[], known).is_err(), "wraps cannot be added after signing");
    let mut cut = item.clone();
    cut.body.pop();
    assert!(cut.open(&tablet, &[], known).is_err());
    assert!(Item::seal(&phone, Draft { from: sakura.id(), to: haru.id(), sent: 1, kind: 1, content: b"x" }, &[]).is_err());
}

#[test]
fn a_wrap_with_another_key_than_the_commitment_is_refused() {
    let ((sakura, phone), (haru, tablet), (_, other)) = (person(), person(), person());
    let draft = Draft { from: sakura.id(), to: haru.id(), sent: 1, kind: 1, content: b"x" };
    let mut item = Item::seal(&phone, draft, &[tablet.public(), other.public()]).unwrap();
    let (ciphertext, shared) = other.public().kem.encapsulate();
    let sealing = wrap_key(item.suite, &shared, &item.id, &ciphertext, &other.endpoint());
    item.wraps[1] = Wrap { key: aead_seal(&sealing, 0, &item.id, &random::<32>()), ciphertext };
    assert_eq!(item.open(&other, &[], |_, _| Some(phone.public())), Err(CryptoError::Open), "the other key does not match the commitment");
}

#[test]
fn old_and_future_items_are_out_of_the_window_and_ids_are_heard_once() {
    let now = 100 * ITEM_WINDOW;
    assert!(in_window(now, now) && in_window(now - ITEM_WINDOW, now) && in_window(now + ITEM_SKEW, now));
    assert!(!in_window(now - ITEM_WINDOW - 1, now) && !in_window(now + ITEM_SKEW + 1, now));
    let mut queue = ItemQueue::default();
    assert!(queue.kept([1; 16], now, now));
    assert!(!queue.kept([1; 16], now, now + 10));
    assert!(queue.heard(&[1; 16]));
    assert!(queue.kept([2; 16], now + 2 * ITEM_WINDOW, now + 2 * ITEM_WINDOW));
    assert!(queue.room_for_one(now + 2 * ITEM_WINDOW), "when room is needed, ids outside the window go first");
}
