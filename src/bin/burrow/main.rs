mod act;
mod client;
mod daemon;
mod folder;
mod inbox;
mod wire;

use std::io::{self, BufRead, Write};

use burrow::{Circle, DeviceEntry, Identity, Node, Relays, Saved, Settings};

use crate::{folder::Folder, wire::Request};

const USAGE: &str = include_str!("usage.txt");

struct Options {
    folder: Folder,
    words: Vec<String>,
    flags: Vec<(String, Option<String>)>,
}

const SWITCHES: &[&str] = &["--no-dht", "--no-root", "--keeper", "--follow", "--auto-confirm", "--all"];

impl Options {
    fn parse(args: &[String]) -> Result<Self, String> {
        let folder = args.first().filter(|a| !a.starts_with("--")).ok_or("which folder?")?;
        let (mut words, mut flags) = (Vec::new(), Vec::new());
        let mut rest = args[1..].iter();
        while let Some(arg) = rest.next() {
            if arg == "--" {
                words.extend(rest.by_ref().cloned());
            } else if SWITCHES.contains(&arg.as_str()) {
                flags.push((arg.clone(), None));
            } else if arg.starts_with("--") {
                flags.push((arg.clone(), Some(rest.next().ok_or(format!("{arg} needs a value"))?.clone())));
            } else {
                words.push(arg.clone());
            }
        }
        Ok(Self { folder: Folder::open(folder)?, words, flags })
    }

    fn has(&self, flag: &str) -> bool {
        self.flags.iter().any(|(f, _)| f == flag)
    }

    fn values(&self, flag: &str) -> Vec<String> {
        self.flags.iter().filter(|(f, _)| f == flag).filter_map(|(_, v)| v.clone()).collect()
    }

    fn value(&self, flag: &str) -> Option<String> {
        self.values(flag).pop()
    }

    fn word(&self, at: usize, what: &str) -> Result<String, String> {
        self.words.get(at).cloned().ok_or_else(|| format!("which {what}?"))
    }

    fn rest(&self, from: usize, what: &str) -> Result<String, String> {
        let text = self.words.get(from..).map(|w| w.join(" ")).unwrap_or_default();
        if text.is_empty() { Err(format!("which {what}?")) } else { Ok(text) }
    }

    fn settings(&self) -> Result<Settings, String> {
        let relays = self.values("--relay");
        let relays = match relays.as_slice() {
            [] => Relays::Public,
            [none] if none == "none" => Relays::None,
            _ => Relays::Own(relays),
        };
        let storage = self.value("--storage").map(|s| s.parse().map_err(|_| "--storage takes a number of bytes")).transpose()?;
        let proxy = self.value("--proxy").map(|text| burrow::Proxy::choose(&text).map_err(|e| e.to_string())).transpose()?.flatten();
        Ok(Settings {
            relays,
            proxy,
            dht: !self.has("--no-dht"),
            bootstrap: Vec::new(),
            data: Some(self.folder.path().to_path_buf()),
            storage,
        })
    }
}

async fn ask(question: &str) -> String {
    print!("{question}");
    let _ = io::stdout().flush();
    tokio::task::spawn_blocking(|| io::stdin().lock().lines().next().and_then(Result::ok).unwrap_or_default()).await.unwrap_or_default()
}

pub async fn stopped() {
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

fn first_list(options: &Options, identity: &Identity) -> Result<(), String> {
    let folder = &options.folder;
    if folder.linked()? {
        return Err("this folder already belongs to a person".into());
    }
    let device = folder.new_device()?;
    let label = options.value("--label").unwrap_or_else(|| "This device".into());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label, added: burrow_now() }]);
    folder.save(&Saved::new(Some(list), Circle::default()))
}

fn burrow_now() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or_default()
}

fn init(options: Options) -> Result<(), String> {
    let identity = Identity::generate();
    first_list(&options, &identity)?;
    if options.has("--no-root") {
        println!("Person {}", identity.id().to_text());
        println!("Recovery phrase (write it down now; it is not kept here and this device cannot change the device list):");
    } else {
        options.folder.keep_identity(&identity)?;
        println!("Person {}", identity.id().to_text());
        println!("This folder now holds the root: it is the keeper device. Anyone who copies the folder can speak for this person.");
        println!("Recovery phrase:");
    }
    println!("{}", identity.recovery_phrase());
    Ok(())
}

async fn recover(options: Options) -> Result<(), String> {
    let phrase = ask("Recovery phrase: ").await;
    println!();
    let old = Identity::from_recovery_phrase(&phrase).ok_or("those are not the words of a recovery phrase")?;
    let folder = &options.folder;
    if let Some(list) = folder.saved()?.and_then(|saved| saved.list) {
        let named = list.keeper() == Some(folder.device()?.public().endpoint);
        if list.person() == old.id() && named && folder.identity()?.is_none() {
            folder.keep_identity(&old)?;
            println!("This folder holds the root again; the device list already names it as keeper.");
            return Ok(());
        }
        return Err("this folder already belongs to a person. Recovery is for when no device is left: link a new device from one that is, or recover into an empty folder".into());
    }
    let device = folder.new_device()?;
    let fresh = Identity::generate();
    let label = options.value("--label").unwrap_or_else(|| "This device".into());
    folder.save(&burrow::recovered(&old, &fresh, DeviceEntry { device: device.public(), label, added: burrow_now() }))?;
    folder.keep_identity(&fresh)?;
    println!("Person {} (recovered from {})", fresh.id().to_text(), old.id().to_text());
    println!("Your new recovery phrase. Write it down; the old one speaks only for the old identity now:");
    println!("{}", fresh.recovery_phrase());
    println!(
        "While `run` runs, friends who cannot reach your old devices find this one for the next 30 days and ask to be friends again: see `burrow requests`."
    );
    Ok(())
}

async fn link(options: Options) -> Result<(), String> {
    let folder = &options.folder;
    if folder.linked()? {
        return Err("this folder already belongs to a person".into());
    }
    let device = folder.new_device()?;
    let node = Node::start(&device, Saved::new(None, Circle::default()), &options.settings()?).await.map_err(|e| e.to_string())?;
    let (offer, joining) = node.offer_link().await.map_err(|e| e.to_string())?;
    println!("On the person's keeper, add a device and type {}", offer.display_code());
    println!("(or open {})", offer.link("burrow"));
    let meeting = joining.meet().await.map_err(|e| e.to_string())?;
    println!("The keeper should show: {}", meeting.words.join(" "));
    if ask("Type yes if the words match: ").await.trim() != "yes" {
        let _ = meeting.decline().await;
        node.close().await;
        return Err("not linked: the words did not match".into());
    }
    println!("Taking the person's friends and keys from the keeper...");
    let joined = meeting.joined(&device.public()).await.map_err(|e| e.to_string())?;
    node.adopt(&joined).await.map_err(|e| e.to_string())?;
    folder.save(&node.saved())?;
    meeting
        .live()
        .await
        .map_err(|e| format!("ready here, but the keeper did not hear it ({e}); it removed this device again, so link anew"))?;
    if joined.keeper {
        let handover =
            meeting.handover(&joined, &device.public()).await.map_err(|e| format!("linked, but the keeper role did not come: {e}"))?;
        folder.keep_identity(&handover.identity)?;
        meeting.taken(&node, &handover).await.map_err(|e| {
            format!("this folder holds the root, but the old keeper did not hear it took the role ({e}); the old keeper stays the keeper")
        })?;
        folder.save(&node.saved())?;
        println!("The keeper role moved here: the device list names this device, and this folder holds the root.");
    }
    let label = joined.list.find(&device.public().endpoint).map(|e| e.label.clone()).unwrap_or_default();
    println!("Linked as \"{label}\", a device of {}.", joined.list.person().to_text());
    node.close().await;
    Ok(())
}

async fn run(options: Options) -> Result<(), String> {
    daemon::not_running(&options.folder).await?;
    let saved = daemon::saved_or_new(&options.folder)?;
    let me = saved.list.as_ref().map(|list| list.person()).ok_or("this folder has no person yet")?;
    let device = options.folder.device()?;
    let node = Node::start(&device, saved, &options.settings()?).await.map_err(|e| e.to_string())?;
    println!("Running as {} (this device {})", me.to_text(), node.id().to_z32());
    let running = daemon::Running { auto_confirm: options.has("--auto-confirm") };
    daemon::run(options.folder, node, running).await?;
    println!("Stopped");
    Ok(())
}

fn offline_status(folder: &Folder) -> Result<(), String> {
    let saved = folder.saved()?.ok_or("this folder is not linked to a person")?;
    let list = saved.list.clone().ok_or("this folder is not linked to a person")?;
    println!("Person {}", list.person().to_text());
    for entry in list.devices() {
        println!("  device {} {}", entry.device.endpoint.to_z32(), entry.label);
    }
    println!("{} friends", saved.circle.friends().count());
    for (_, friend) in saved.circle.friends() {
        println!("  {}", friend.name);
    }
    Ok(())
}

fn request(command: &str, options: &Options) -> Result<Request, String> {
    let o = options;
    Ok(match command {
        "devices" => Request::Devices,
        "device" => match o.word(0, "device command (link, remove, rename)")?.as_str() {
            "link" => Request::DeviceLink {
                target: o.word(1, "code or link")?,
                label: o.value("--label").unwrap_or_else(|| "New device".into()),
                keeper: o.has("--keeper"),
            },
            "remove" => Request::DeviceRemove { endpoint: o.word(1, "device")? },
            "rename" => Request::DeviceRename { endpoint: o.word(1, "device")?, label: o.rest(2, "label")? },
            other => return Err(format!("unknown device command {other}")),
        },
        "invite" => Request::Invite,
        "request" => Request::Ask { invite: o.word(0, "invite link")?, name: o.value("--name").ok_or("--name: the name they see")? },
        "requests" => Request::Requests,
        "accept" => Request::Accept { person: o.word(0, "person")?, name: o.value("--name").ok_or("--name: the name they see")? },
        "decline" => Request::Decline { person: o.word(0, "person")? },
        "remove" => Request::Remove { person: o.word(0, "person")? },
        "friends" => Request::Friends,
        "send" => Request::Send {
            person: o.word(0, "person")?,
            text: if o.has("--attach") { o.words.get(1..).map(|w| w.join(" ")).unwrap_or_default() } else { o.rest(1, "text")? },
            reply: o.value("--reply"),
            attach: o.values("--attach"),
        },
        "inbox" => Request::Inbox { follow: o.has("--follow") },
        "confirm" => Request::Confirm { ids: o.words.clone() },
        "fetch" => {
            Request::Fetch { person: o.word(0, "person")?, attachment: o.word(1, "attachment id")?, out: o.word(2, "file to write")? }
        }
        "post" => Request::Post { person: o.word(0, "person")?, text: o.rest(1, "text")? },
        "room" => match o.word(0, "room command (host, join, say, members, events, leave)")?.as_str() {
            "host" => Request::RoomHost {
                name: o.value("--name").unwrap_or_else(|| "Host".into()),
                secret: o.value("--secret").ok_or("--secret")?,
            },
            "join" => Request::RoomJoin {
                host: o.word(1, "host device")?,
                name: o.value("--name").unwrap_or_else(|| "Guest".into()),
                secret: o.value("--secret").ok_or("--secret")?,
            },
            "say" => Request::RoomSay {
                to: o.value("--to").map(|t| t.parse().map_err(|_| "--to takes a slot number")).transpose()?,
                text: o.rest(1, "text")?,
            },
            "members" => Request::RoomMembers,
            "events" => Request::RoomEvents { follow: o.has("--follow") },
            "leave" => Request::RoomLeave,
            other => return Err(format!("unknown room command {other}")),
        },
        "push" => match o.word(0, "push command (set)")?.as_str() {
            "set" => Request::PushSet { urls: o.words[1..].to_vec() },
            other => return Err(format!("unknown push command {other}")),
        },
        "storage" => {
            Request::Storage { cap: o.value("--cap").map(|c| c.parse().map_err(|_| "--cap takes a number of bytes")).transpose()? }
        }
        "stop" => Request::Stop,
        other => return Err(format!("unknown command {other}; `burrow help` lists them")),
    })
}

async fn dispatch(args: &[String]) -> Result<(), String> {
    let Some(command) = args.first().map(String::as_str) else {
        println!("{USAGE}");
        return Ok(());
    };
    if ["help", "--help", "-h"].contains(&command) {
        println!("{USAGE}");
        return Ok(());
    }
    let options = Options::parse(&args[1..])?;
    match command {
        "init" => init(options),
        "recover" => recover(options).await,
        "link" => link(options).await,
        "run" => run(options).await,
        "status" => match client::call(&options.folder, &Request::Status).await {
            Err(error) if error.starts_with("burrow is not running") => offline_status(&options.folder),
            other => other,
        },
        command => client::call(&options.folder, &request(command, &options)?).await,
    }
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if let Err(error) = dispatch(&args).await {
        eprintln!("{error}");
        std::process::exit(1);
    }
}
