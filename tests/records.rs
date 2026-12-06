use burrow::{Device, RecordKey, Records};
use n0_mainline::Testnet;

#[tokio::test]
async fn a_room_is_found_by_its_game_and_passphrase_only() {
    let testnet = Testnet::new(5).await.unwrap();
    let host = Records::with_bootstrap(&testnet.bootstrap).unwrap();
    let guest = Records::with_bootstrap(&testnet.bootstrap).unwrap();
    let player = Device::generate();

    host.open_room(&RecordKey::room(0x0100_0000_0000_1000, "Blue Shell"), &player).await.unwrap();

    assert_eq!(guest.find_room(&RecordKey::room(0x0100_0000_0000_1000, "  blue   shell ")).await, Some(player.endpoint()));
    assert_eq!(guest.find_room(&RecordKey::room(0x0100_0000_0000_1000, "red shell")).await, None);
    assert_eq!(guest.find_room(&RecordKey::room(0x0100_0000_0000_2000, "blue shell")).await, None);
}

#[tokio::test]
async fn the_newest_record_wins() {
    let testnet = Testnet::new(5).await.unwrap();
    let records = Records::with_bootstrap(&testnet.bootstrap).unwrap();
    let room = RecordKey::room(1, "again");
    let (first, second) = (Device::generate(), Device::generate());

    records.open_room(&room, &first).await.unwrap();
    records.open_room(&room, &second).await.unwrap();

    assert_eq!(records.find_room(&room).await, Some(second.endpoint()));
}

#[tokio::test]
async fn a_letter_waits_for_its_reader_only() {
    let testnet = Testnet::new(5).await.unwrap();
    let records = Records::with_bootstrap(&testnet.bootstrap).unwrap();
    let (sender, reader, other) = (Device::generate(), Device::generate(), Device::generate());

    records.post(&sender, reader.endpoint(), b"friend request").await.unwrap();

    let letters = records.collect(&reader).await;
    assert_eq!(letters.len(), 1);
    assert_eq!((letters[0].from, letters[0].body.as_slice()), (sender.endpoint(), b"friend request".as_slice()));
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
    assert!(letters[0].sent.abs_diff(now) < 60, "the letter says when it was written");
    assert!(records.collect(&other).await.is_empty());
    assert!(records.collect(&sender).await.is_empty());
}

#[tokio::test]
async fn a_room_names_only_a_host_who_signed_it() {
    let testnet = Testnet::new(5).await.unwrap();
    let records = Records::with_bootstrap(&testnet.bootstrap).unwrap();
    let room = RecordKey::room(0x0100_0000_0000_3000, "green shell");
    let (someone, host) = (Device::generate(), Device::generate());
    let forged = [someone.endpoint().as_bytes().as_slice(), &u64::MAX.to_be_bytes(), &[0; 64]].concat();
    records.publish(&room, &forged).await.unwrap();
    assert_eq!(records.find_room(&room).await, None);
    records.open_room(&room, &host).await.unwrap();
    assert_eq!(records.find_room(&room).await, Some(host.endpoint()));
}
