mod act;
mod client;
mod daemon;
mod folder;
mod groups;
mod inbox;
mod parse;
mod rooms;
mod wire;

use std::io::{self, BufRead, Write};

use std::sync::Arc;

use burrow::{
    Relays, Settings,
    app::{self, BurrowEvent, BurrowEvents, BurrowLinkUi, Config, Opening},
};

use crate::{
    folder::Folder,
    inbox::{Inbox, Sink},
    wire::Request,
};

const USAGE: &str = include_str!("usage.txt");

struct Options {
    folder: Folder,
    words: Vec<String>,
    flags: Vec<(String, Option<String>)>,
}

const SWITCHES: &[&str] = &["--no-dht", "--no-lan", "--no-root", "--keeper", "--follow", "--prefetch", "--all"];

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

    fn config(&self) -> Result<Config, String> {
        let prefetch = if self.has("--prefetch") { u64::MAX } else { 0 };
        let days = self.value("--keep-days").map(|d| d.parse().map_err(|_| "--keep-days takes a number of days")).transpose()?;
        let retention = app::Retention { days, per_conversation: None };
        Ok(Config { settings: self.settings()?, prefetch, retention, ..Config::default() })
    }

    fn settings(&self) -> Result<Settings, String> {
        let relays = self.values("--relay");
        let extra = self.values("--extra-relay");
        let relays = match relays.as_slice() {
            [] if extra.is_empty() => Relays::Public,
            [] => Relays::Also(extra),
            [none] if none == "none" => Relays::None,
            _ => Relays::Own(relays.into_iter().chain(extra).collect()),
        };
        let storage = self.value("--storage").map(|s| s.parse().map_err(|_| "--storage takes a number of bytes")).transpose()?;
        let (proxy, direct_too) = burrow::Proxy::pick(self.value("--proxy").as_deref()).map_err(|e| e.to_string())?;
        let nostr = match self.values("--nostr").as_slice() {
            [] => burrow::NOSTR_RELAYS.iter().map(|url| url.to_string()).collect(),
            [none] if none == "none" => Vec::new(),
            urls => urls.to_vec(),
        };
        let mail_relays = match self.values("--mail").as_slice() {
            [] => burrow::MAIL_RELAYS.iter().map(|relay| relay.to_string()).collect(),
            [none] if none == "none" => Vec::new(),
            relays => relays.to_vec(),
        };
        Ok(Settings {
            relays,
            proxy,
            direct_too,
            dht: !self.has("--no-dht"),
            bootstrap: Vec::new(),
            nostr,
            lan: !self.has("--no-lan"),
            data: Some(self.folder.path().to_path_buf()),
            storage,
            mail_relays,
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

struct Quiet;

impl BurrowEvents for Quiet {
    fn event(&self, event: BurrowEvent) {
        if let BurrowEvent::Trouble { reason } = event {
            eprintln!("{reason}");
        }
    }
}

fn offline() -> Config {
    Config {
        settings: Settings {
            relays: Relays::None,
            dht: false,
            nostr: Vec::new(),
            lan: false,
            mail_relays: Vec::new(),
            ..Settings::default()
        },
        ..Config::default()
    }
}

async fn open(folder: &Folder, config: Config, events: Arc<dyn BurrowEvents>) -> Result<Opening, String> {
    app::open(folder.storage(), events, config).await.map_err(|e| e.to_string())
}

fn label(options: &Options) -> String {
    options.value("--label").unwrap_or_else(|| "This device".into())
}

async fn init(options: Options) -> Result<(), String> {
    let Opening::NeedsSetup(setup) = open(&options.folder, offline(), Arc::new(Quiet)).await? else {
        return Err("this folder already belongs to a person".into());
    };
    let keep_root = !options.has("--no-root");
    let (app, phrase) = setup.create(label(&options), keep_root).await.map_err(|e| e.to_string())?;
    println!("Person {}", app.me().map_err(|e| e.to_string())?.person);
    if keep_root {
        println!("This folder now holds the root: it is the keeper device. Anyone who copies the folder can speak for this person.");
        println!("Recovery phrase:");
    } else {
        println!("Recovery phrase (write it down now; it is not kept here and this device cannot change the device list):");
    }
    println!("{phrase}");
    app.close().await.map_err(|e| e.to_string())
}

async fn recover(options: Options) -> Result<(), String> {
    let phrase = ask("Recovery phrase: ").await;
    println!();
    match open(&options.folder, offline(), Arc::new(Quiet)).await? {
        Opening::Ready(app) => {
            let restored = app.restore_root(&phrase).await;
            app.close().await.map_err(|e| e.to_string())?;
            restored.map_err(|e| {
                format!("{e}. Recovery is for when no device is left: link a new device from one that is, or recover into an empty folder")
            })?;
            println!("This folder holds the root again; the device list already names it as keeper.");
        }
        Opening::NeedsSetup(setup) => {
            let (app, phrase) = setup.recover(&phrase, label(&options)).await.map_err(|e| e.to_string())?;
            let me = app.me().map_err(|e| e.to_string())?;
            app.close().await.map_err(|e| e.to_string())?;
            println!("Person {} (recovered)", me.person);
            println!("Your new recovery phrase. Write it down; the old one speaks only for the old identity now:");
            println!("{phrase}");
            println!(
                "While `run` runs, friends who cannot reach your old devices find this one for the next 30 days and ask to be friends again: see `burrow requests`."
            );
        }
    }
    Ok(())
}

struct Terminal;

#[async_trait::async_trait]
impl BurrowLinkUi for Terminal {
    fn show_code(&self, code: String, link: String) {
        println!("On the person's keeper, add a device and type {code}");
        println!("(or open {link})");
    }

    async fn confirm_words(&self, words: Vec<String>) -> bool {
        println!("The keeper should show: {}", words.join(" "));
        let yes = ask("Type yes if the words match: ").await.trim() == "yes";
        if yes {
            println!("Taking the person's friends and keys from the keeper...");
        }
        yes
    }
}

async fn link(options: Options) -> Result<(), String> {
    let Opening::NeedsSetup(setup) = open(&options.folder, options.config()?, Arc::new(Quiet)).await? else {
        return Err("this folder already belongs to a person".into());
    };
    let app = setup.link_this_device(Arc::new(Terminal)).await.map_err(|e| e.to_string())?;
    let me = app.me().map_err(|e| e.to_string())?;
    if me.keeper && me.holds_root {
        println!("The keeper role moved here: the device list names this device, and this folder holds the root.");
    } else if me.holds_root {
        println!("This folder holds the root, but the old keeper did not hear it took the role; the old keeper stays the keeper.");
    }
    let label = app.devices().into_iter().find(|d| d.this).map(|d| d.label).unwrap_or_default();
    println!("Linked as \"{label}\", a device of {}.", me.person);
    app.close().await.map_err(|e| e.to_string())
}

async fn run(options: Options) -> Result<(), String> {
    daemon::not_running(&options.folder).await?;
    let (inbox, room_events) = (Arc::new(Inbox::new()), Arc::new(Inbox::new()));
    let (reopened, opened_again) = tokio::sync::mpsc::unbounded_channel();
    let sink = Sink { inbox: inbox.clone(), room: room_events.clone(), reopened };
    let Opening::Ready(app) = open(&options.folder, options.config()?, Arc::new(sink)).await? else {
        return Err("this folder has no person yet: run `burrow init` or `burrow link` first".into());
    };
    println!("Running as {} (this device {})", app.me().map_err(|e| e.to_string())?.person, app.network().id().to_z32());
    daemon::run(options.folder, app, daemon::Wired { inbox, room_events, reopened: opened_again }).await?;
    println!("Stopped");
    Ok(())
}

fn offline_status(folder: &Folder) -> Result<(), String> {
    let saved = app::stored_state(folder.storage().as_ref()).map_err(|e| e.to_string())?;
    let list = saved.as_ref().and_then(|s| s.list.clone()).ok_or("this folder is not linked to a person")?;
    let saved = saved.expect("a state with a list");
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
        "init" => init(options).await,
        "recover" => recover(options).await,
        "link" => link(options).await,
        "run" => run(options).await,
        "status" => match client::call(&options.folder, &Request::Status).await {
            Err(error) if error.starts_with("burrow is not running") => offline_status(&options.folder),
            other => other,
        },
        command => client::call(&options.folder, &parse::request(command, &options)?).await,
    }
}

#[tokio::main]
async fn main() {
    if let Ok(filter) = std::env::var("BURROW_LOG") {
        let _ =
            tracing_subscriber::fmt().with_env_filter(tracing_subscriber::EnvFilter::new(filter)).with_writer(std::io::stderr).try_init();
    }
    let args: Vec<String> = std::env::args().skip(1).collect();
    if let Err(error) = dispatch(&args).await {
        eprintln!("{error}");
        std::process::exit(1);
    }
}
