use burrow::{Circle, Device, DeviceEntry, Error, Identity, Node, Relays, Saved, Settings, ffi::BurrowError};

fn local() -> Settings {
    Settings { relays: Relays::None, dht: false, pkarr: Vec::new(), nostr: Vec::new(), lan: false, ..Settings::default() }
}

async fn node() -> std::sync::Arc<Node> {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    Node::start(&device, Saved::new(Some(list), Circle::default()), &local()).await.unwrap()
}

#[tokio::test]
async fn a_device_that_does_not_answer_is_a_network_error_and_a_refusal_is_not() {
    let (sakura, haru) = (node().await, node().await);
    sakura.learn(haru.addr());
    let invite = haru.invite().unwrap();
    haru.close().await;
    let error = sakura.request(&invite, "Sakura".into()).await.unwrap_err();
    assert!(matches!(error, Error::Network(_)), "{error:?}");
    assert!(matches!(BurrowError::from(error), BurrowError::Network(_)));
    let refused = sakura.request(&sakura.invite().unwrap(), "Sakura".into()).await.unwrap_err();
    assert!(matches!(BurrowError::from(refused), BurrowError::Inner(Error::Refused(_))));
}
