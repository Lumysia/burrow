use std::{
    io::{BufRead, BufReader, Write},
    process::{Child, Command, Stdio},
    sync::mpsc,
    time::Duration,
};

use burrow::{Circle, Device, DeviceEntry, Identity, Message, Node, Relays, Saved, Settings};
use iroh::EndpointAddr;
use tokio::time::timeout;

fn local() -> Settings {
    Settings {
        relays: Relays::None,
        proxy: Default::default(),
        direct_too: false,
        dht: false,
        bootstrap: Vec::new(),
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        data: None,
        storage: None,
        mail_relays: Vec::new(),
    }
}

fn entry(device: &Device, label: &str) -> DeviceEntry {
    DeviceEntry { device: device.public(), label: label.into(), added: 0 }
}

struct Daemon(Child);

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn spawn(args: &[&str]) -> (Daemon, mpsc::Receiver<String>) {
    let mut child = Command::new(env!("CARGO_BIN_EXE_burrow"))
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .unwrap();
    let (lines, out) = mpsc::channel();
    let stdout = child.stdout.take().unwrap();
    std::thread::spawn(move || {
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            if lines.send(line).is_err() {
                return;
            }
        }
    });
    (Daemon(child), out)
}

fn line(out: &mpsc::Receiver<String>, starting: &str) -> String {
    loop {
        let line = out.recv_timeout(Duration::from_secs(30)).expect("the daemon spoke");
        if let Some(rest) = line.trim().strip_prefix(starting) {
            return rest.to_string();
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_always_on_device_delivers_what_the_phone_could_not() {
    let folder = std::env::temp_dir().join(format!("burrow-daemon-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&folder);
    let dir = folder.to_str().unwrap();
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let haru_list = haru.list(vec![entry(&tablet, "Tablet")]);
    let on_phone =
        Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default()), &local()).await.unwrap();
    let on_tablet = Node::start(&tablet, Saved::new(Some(haru_list.clone()), Circle::default()), &local()).await.unwrap();
    on_phone.learn(on_tablet.addr());
    on_tablet.learn(on_phone.addr());
    on_phone.request(&on_tablet.invite().unwrap(), "Sakura".into()).await.unwrap();
    on_tablet.next_message().await.unwrap();
    on_tablet.accept(sakura.id(), "Haru".into()).await.unwrap();
    on_phone.next_message().await.unwrap();

    let (mut linking, out) = spawn(&["link", dir, "--relay", "none", "--no-dht", "--mail", "none"]);
    let link = line(&out, "(or open ").trim_end_matches(')').to_string();
    let keeper = on_phone.link_device(&link).await.unwrap();
    let words = line(&out, "The keeper should show: ");
    assert_eq!(words, keeper.words.join(" "));
    linking.0.stdin.as_mut().unwrap().write_all(b"yes\n").unwrap();
    let listed = keeper.confirm(&on_phone, &sakura, "home server".into(), false).await.unwrap();
    assert!(linking.0.wait().unwrap().success());
    assert_eq!(listed.devices().len(), 2);

    let (running, out) = spawn(&["run", dir, "--prefetch", "--relay", "none", "--no-dht", "--mail", "none"]);
    line(&out, "Running as ");
    let status = Command::new(env!("CARGO_BIN_EXE_burrow")).args(["status", dir]).output().unwrap();
    let status: serde_json::Value = serde_json::from_slice(&status.stdout).unwrap();
    let address = status["address"].as_str().unwrap().to_string();
    let bytes = data_encoding::BASE32_NOPAD.decode(address.to_uppercase().as_bytes()).unwrap();
    let daemon: EndpointAddr = postcard::from_bytes(&bytes).unwrap();
    on_phone.learn(daemon.clone());
    on_phone.catch_up().await;
    let knows_haru = || {
        let out = Command::new(env!("CARGO_BIN_EXE_burrow")).args(["status", dir]).output().unwrap();
        String::from_utf8_lossy(&out.stdout).contains("\"friends\":1")
    };
    timeout(Duration::from_secs(10), async {
        while !knows_haru() {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("the always-on device took the friendships from the phone");

    let cli = |args: &[&str]| -> serde_json::Value {
        let out = Command::new(env!("CARGO_BIN_EXE_burrow")).args(args).output().unwrap();
        assert!(out.status.success(), "{args:?}: {}", String::from_utf8_lossy(&out.stderr));
        serde_json::from_slice(&out.stdout).unwrap()
    };
    let friend = &cli(&["friends", dir])["friends"][0];
    assert!(friend["online"].is_boolean() && friend["last_seen"].is_u64(), "{friend}");
    let set = cli(&["presence", dir, "Kart", "night", "--friends", "online"]);
    assert_eq!(set["presence"]["doing"], "Kart night", "this device shows the full presence");
    let phone_id = phone.endpoint().to_z32();
    cli(&["device", dir, "color", &phone_id, "#7FB3FF"]);
    let phone_row =
        || cli(&["devices", dir])["devices"].as_array().unwrap().iter().find(|d| d["device"] == phone_id.as_str()).unwrap().clone();
    on_phone.catch_up().await;
    let listed = timeout(Duration::from_secs(20), async {
        loop {
            let row = phone_row();
            if row["online"] == true {
                return row;
            }
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
    })
    .await
    .expect("the phone shows online on the always-on device");
    assert_eq!((listed["color"].as_str(), listed["online"].as_bool()), (Some("#7FB3FF"), Some(true)), "{listed}");
    assert!(listed["last_seen"].as_u64().unwrap() > 0);
    let profile = cli(&["profile", dir, "--name", "Home", "--field", "test.animal=fox"]);
    assert_eq!(profile["fields"]["test.animal"], "fox");

    let saved = on_tablet.circle();
    on_tablet.close().await;
    on_phone.send_direct(haru.id(), "the server has it", None, Vec::new()).await.unwrap();
    let server_has_it = || {
        let out = Command::new(env!("CARGO_BIN_EXE_burrow")).args(["inbox", dir]).output().unwrap();
        String::from_utf8_lossy(&out.stdout).contains("the server has it")
    };
    timeout(Duration::from_secs(10), async {
        while !server_has_it() {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("the phone handed its own copy to the always-on device");
    on_phone.close().await;

    let back = Node::start(&tablet, Saved::new(Some(haru_list), saved), &local()).await.unwrap();
    back.learn(daemon);
    back.catch_up().await;
    let text = timeout(Duration::from_secs(20), async {
        loop {
            if let Some((_, Message::Direct { text, .. })) = back.next_message().await {
                return text;
            }
        }
    })
    .await
    .expect("the always-on device delivered it");
    assert_eq!(text, "the server has it");

    let mut running = running;
    assert!(Command::new("kill").args(["-TERM", &running.0.id().to_string()]).status().unwrap().success());
    assert_eq!(line(&out, "Stopped"), "");
    assert!(running.0.wait().unwrap().success());
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&folder).unwrap().permissions().mode() & 0o777, 0o700);
    }

    let circle = folder.join("v1/state");
    let mut broken = std::fs::read(&circle).unwrap();
    broken.truncate(broken.len() / 2);
    std::fs::write(&circle, &broken).unwrap();
    let (mut refused, _) = spawn(&["run", dir, "--relay", "none", "--no-dht", "--mail", "none"]);
    assert!(!refused.0.wait().unwrap().success());
    assert_eq!(std::fs::read(&circle).unwrap(), broken);
    let _ = std::fs::remove_dir_all(folder);
}

#[test]
fn run_refuses_a_folder_without_its_device_key() {
    let place = std::env::temp_dir().join(format!("burrow-nokey-{}", std::process::id()));
    std::fs::create_dir_all(&place).unwrap();
    let (identity, device) = (burrow::Identity::generate(), Device::generate());
    let saved = Saved::new(Some(identity.list(vec![entry(&device, "Server")])), Circle::default());
    std::fs::create_dir_all(place.join("v1")).unwrap();
    std::fs::write(place.join("v1/state"), saved.to_bytes()).unwrap();
    let out = Command::new(env!("CARGO_BIN_EXE_burrow")).args(["run", place.to_str().unwrap()]).output().unwrap();
    assert!(!out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("no device key"), "{}", String::from_utf8_lossy(&out.stderr));
    assert!(!place.join("v1/device").exists(), "no key is made up for a folder that should have one");
    let _ = std::fs::remove_dir_all(place);
}
