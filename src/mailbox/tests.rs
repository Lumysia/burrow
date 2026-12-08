use super::{host::Store, *};

fn limits() -> MailboxLimits {
    MailboxLimits { total_bytes: 64 << 10, per_sender_bytes: 8 << 10, max_item_bytes: 4 << 10, keep_days: 2 }
}

#[test]
fn a_mailbox_takes_only_items_with_a_registered_token_and_gives_them_only_to_the_owner() {
    let (seed, friend, stranger) = ([3; 32], crate::Identity::generate().id(), crate::Identity::generate().id());
    let (now, day) = (100 * DAY + 50, 100);
    let key = owner(&seed, day);
    let mailbox = mailbox_of(&key.verifying_key());
    let theirs = token(&token_key(&seed, &friend), day);
    let mut store = Store::default();
    let registered = store.answer(Ask::Register(vec![sign_register(&key, vec![token_hash(&theirs)], (day + 1) * DAY)]), &limits(), now);
    assert!(matches!(registered, Answer::Done));

    let item = pad(b"sealed item").unwrap();
    assert_eq!(item.len(), 1024, "padded to the first bucket");
    let deposit = |token| Ask::Deposit { mailbox, token, item: item.clone() };
    assert!(matches!(store.answer(deposit(theirs), &limits(), now), Answer::Done));
    let other = token(&token_key(&seed, &stranger), day);
    assert!(matches!(store.answer(deposit(other), &limits(), now), Answer::Refused(_)), "no token was issued for it");
    let big = Ask::Deposit { mailbox, token: theirs, item: pad(&[0; 5000]).unwrap() };
    assert!(matches!(store.answer(big, &limits(), now), Answer::Refused(_)), "over the item size");
    for _ in 0..7 {
        assert!(matches!(store.answer(deposit(theirs), &limits(), now), Answer::Done));
    }
    assert!(matches!(store.answer(deposit(theirs), &limits(), now), Answer::Refused(_)), "over the per-sender share");

    let wrong = owner(&[4; 32], day);
    match store.answer(Ask::Fetch(vec![sign_fetch(&wrong, now)]), &limits(), now) {
        Answer::Items(items) => assert!(items.is_empty()),
        _ => panic!("an empty answer"),
    }
    match store.answer(Ask::Fetch(vec![sign_fetch(&key, now)]), &limits(), now) {
        Answer::Items(items) => assert_eq!((items.len(), unpad(&items[0])), (8, Some(&b"sealed item"[..]))),
        _ => panic!("the items"),
    }
    assert!(matches!(store.answer(Ask::Fetch(vec![sign_fetch(&key, now - 3600)]), &limits(), now), Answer::Refused(_)), "a replayed proof");
}

#[test]
fn a_mailbox_link_reads_back() {
    let id = iroh::SecretKey::generate().public();
    let relay: RelayUrl = "https://relay.example.org./".parse().unwrap();
    let addr = read_link(&mailbox_link(id, &relay)).unwrap();
    assert_eq!((addr.id, addr.relay_urls().next().cloned()), (id, Some(relay)));
    assert!(read_link("https://example.org").is_err());
}
