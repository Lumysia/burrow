use std::{
    io::{self, BufRead, Write},
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use burrow::{Circle, Device, Message, Node, PersonId, Relays, Saved, Settings};

const USAGE: &str = "Burrow, an always-on device for one person.

usage:
  burrow link <folder> [--relay <url>]...
      Become a device of a person. Prints a code to type on their keeper,
      then the four words to compare.
  burrow run <folder> [--storage <bytes>] [--relay <url>]...
      (--storage: attachments kept at most, 2 GiB by default, 0 for no limit)
      Stay online: deliver what the person's other devices could not,
      keep items for friends, and fetch attachments sent to the person.
  burrow status <folder>
      Show whose device this is, the person's devices and their friends.

--relay none uses direct connections only; without --relay, n0's public relays.
--no-dht keeps off the Mainline DHT (friends then need the address run prints).";

const CATCH_UP: Duration = Duration::from_secs(15 * 60);

struct Folder(PathBuf);

impl Folder {
    fn read(&self, name: &str) -> Option<Vec<u8>> {
        std::fs::read(self.0.join(name)).ok()
    }

    fn load<T>(&self, name: &str, decode: impl FnOnce(&[u8]) -> Option<T>) -> Result<Option<T>, String> {
        let bytes = match std::fs::read(self.0.join(name)) {
            Ok(bytes) => bytes,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(format!("{name}: {error}")),
        };
        decode(&bytes).map(Some).ok_or_else(|| {
            format!("{name} in {} does not read; not starting, so nothing is overwritten. Restore it from a backup.", self.0.display())
        })
    }

    fn write(&self, name: &str, bytes: &[u8]) -> io::Result<()> {
        let path = self.0.join(name);
        let partial = self.0.join(format!(".{name}.part"));
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create(true).truncate(true);
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
        let mut file = options.open(&partial)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        std::fs::rename(partial, path)
    }

    fn device(&self) -> io::Result<Device> {
        let bytes = self.read("device").ok_or_else(|| io::Error::other("this folder has no device key"))?;
        Device::from_bytes(&bytes).map_err(|_| io::Error::other("the device file does not read"))
    }

    fn new_device(&self) -> io::Result<Device> {
        if self.read("device").is_some() {
            return self.device();
        }
        let device = Device::generate();
        self.write("device", &device.to_bytes())?;
        Ok(device)
    }

    fn saved(&self) -> Result<Option<Saved>, String> {
        self.load("state", |b| Saved::from_bytes(b).ok())
    }

    fn save(&self, saved: &Saved) -> io::Result<()> {
        self.write("state", &saved.to_bytes())
    }
}

struct Options {
    folder: Folder,
    relays: Relays,
    storage: Option<u64>,
    dht: bool,
}

fn options(args: &[String]) -> Result<Options, String> {
    let folder = args.first().filter(|a| !a.starts_with("--")).ok_or("which folder?")?;
    let (mut relays, mut storage, mut dht) = (Vec::new(), None, true);
    let mut rest = args[1..].iter();
    while let Some(flag) = rest.next() {
        if flag == "--no-dht" {
            dht = false;
            continue;
        }
        let value = rest.next().ok_or(format!("{flag} needs a value"))?;
        match flag.as_str() {
            "--relay" => relays.push(value.clone()),
            "--storage" => storage = Some(value.parse().map_err(|_| "--storage takes a number of bytes")?),
            _ => return Err(format!("unknown option {flag}")),
        }
    }
    let relays = match relays.as_slice() {
        [] => Relays::Public,
        [none] if none == "none" => Relays::None,
        _ => Relays::Own(relays),
    };
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(folder).map_err(|e| format!("{folder}: {e}"))?;
    #[cfg(unix)]
    std::fs::set_permissions(folder, std::os::unix::fs::PermissionsExt::from_mode(0o700)).map_err(|e| format!("{folder}: {e}"))?;
    Ok(Options { folder: Folder(PathBuf::from(folder)), relays, storage, dht })
}

fn settings(options: &Options) -> Settings {
    Settings {
        relays: options.relays.clone(),
        dht: options.dht,
        bootstrap: Vec::new(),
        data: Some(options.folder.0.clone()),
        storage: options.storage,
    }
}

async fn ask(question: &str) -> String {
    print!("{question}");
    let _ = io::stdout().flush();
    tokio::task::spawn_blocking(|| io::stdin().lock().lines().next().and_then(Result::ok).unwrap_or_default()).await.unwrap_or_default()
}

async fn link(options: Options) -> Result<(), String> {
    let folder = &options.folder;
    if folder.saved()?.is_some_and(|saved| saved.list.is_some()) {
        return Err("this folder already belongs to a person".into());
    }
    let device = folder.new_device().map_err(|e| e.to_string())?;
    let node = Node::start(&device, Saved::new(None, Circle::default()), &settings(&options)).await.map_err(|e| e.to_string())?;
    let (offer, joining) = node.offer_link().await.map_err(|e| e.to_string())?;
    println!("On the person's keeper, add a device and type {}", offer.display_code());
    println!("(or open {})", offer.link("burrow"));
    let meeting = joining.meet().await.map_err(|e| e.to_string())?;
    println!("The keeper should show: {}", meeting.words.join(" "));
    if ask("Type yes if the words match: ").await.trim() != "yes" {
        node.close().await;
        return Err("not linked".into());
    }
    let joined = meeting.joined(&device.public()).await.map_err(|e| e.to_string())?;
    if joined.root.is_some() {
        node.close().await;
        return Err("a headless device does not take the keeper role; link it as a plain device".into());
    }
    node.adopt(&joined).await.map_err(|e| e.to_string())?;
    folder.save(&node.saved()).map_err(|e| e.to_string())?;
    println!("Taking the person's friends from the keeper...");
    node.catch_up().await;
    let saved = node.joined().await;
    folder.save(&saved).map_err(|e| e.to_string())?;
    println!("Linked as a device of {}. Name it on the keeper, for example \"home server\".", joined.list.person().to_text());
    node.close().await;
    Ok(())
}

fn about(direct: &Message, me: PersonId) -> Option<(PersonId, Vec<burrow::Attachment>)> {
    let Message::Direct { with, mine, attachments, .. } = direct else { return None };
    let from = if *mine { me } else { PersonId::from_text(with)? };
    Some((from, attachments.clone()))
}

async fn run(options: Options) -> Result<(), String> {
    let folder = &options.folder;
    let saved = folder.saved()?.filter(|saved| saved.list.is_some()).ok_or("link this folder to a person first")?;
    let me = saved.list.as_ref().map(|list| list.person()).ok_or("link this folder to a person first")?;
    let device = folder.device().map_err(|e| e.to_string())?;
    let node = Node::start(&device, saved, &settings(&options)).await.map_err(|e| e.to_string())?;
    println!("Running as {} ({})", me.to_text(), node.id());
    let address = data_encoding::BASE32_NOPAD.encode(&postcard::to_stdvec(&node.addr()).expect("an address encodes")).to_lowercase();
    println!("Address {address}");

    let (kept, mut to_confirm) = tokio::sync::mpsc::unbounded_channel::<Vec<u8>>();
    let saving = {
        let node = node.clone();
        let folder = Folder(folder.0.clone());
        tokio::spawn(async move {
            loop {
                let ids = tokio::select! {
                    _ = node.next_saved() => Vec::new(),
                    Some(id) = to_confirm.recv() => vec![id],
                };
                match folder.save(&node.saved()) {
                    Ok(()) => node.confirm(&ids).await,
                    Err(error) => eprintln!("could not save: {error}"),
                }
            }
        })
    };
    let catching_up = {
        let node = node.clone();
        tokio::spawn(async move {
            loop {
                node.catch_up().await;
                tokio::time::sleep(CATCH_UP).await;
            }
        })
    };
    let fetching = {
        let node = node.clone();
        tokio::spawn(async move {
            while let Some((_, message)) = node.next_message().await {
                let Some((from, attachments)) = about(&message, me) else { continue };
                if let Message::Direct { id, .. } = &message {
                    let _ = kept.send(id.clone());
                }
                for attachment in attachments {
                    let node: Arc<Node> = node.clone();
                    tokio::spawn(async move {
                        if let Err(error) = node.prefetch_attachment(from, &attachment).await {
                            eprintln!("could not fetch {}: {error}", attachment.name);
                        }
                    });
                }
            }
        })
    };
    stopped().await;
    for task in [saving, catching_up, fetching] {
        task.abort();
        let _ = task.await;
    }
    folder.save(&node.saved()).map_err(|e| e.to_string())?;
    node.close().await;
    println!("Stopped");
    Ok(())
}

async fn stopped() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        if let Ok(mut term) = signal(SignalKind::terminate()) {
            tokio::select! {
                _ = tokio::signal::ctrl_c() => {}
                _ = term.recv() => {}
            }
            return;
        }
    }
    let _ = tokio::signal::ctrl_c().await;
}

fn status(folder: &Path) -> Result<(), String> {
    let folder = Folder(folder.to_path_buf());
    let saved = folder.saved()?.ok_or("this folder is not linked to a person")?;
    let list = saved.list.clone().ok_or("this folder is not linked to a person")?;
    println!("Person {}", list.person().to_text());
    for entry in list.devices() {
        println!("  device {} {}", entry.device.endpoint, entry.label);
    }
    let circle = saved.circle;
    println!("{} friends", circle.friends().count());
    for (_, friend) in circle.friends() {
        println!("  {}", friend.name);
    }
    Ok(())
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let result = match args.first().map(String::as_str) {
        Some("link") => match options(&args[1..]) {
            Ok(options) => link(options).await,
            Err(error) => Err(error),
        },
        Some("run") => match options(&args[1..]) {
            Ok(options) => run(options).await,
            Err(error) => Err(error),
        },
        Some("status") => args.get(1).ok_or_else(|| "which folder?".to_string()).and_then(|f| status(Path::new(f))),
        _ => {
            println!("{USAGE}");
            return;
        }
    };
    if let Err(error) = result {
        eprintln!("{error}");
        std::process::exit(1);
    }
}
