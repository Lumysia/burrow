use std::{
    collections::HashMap,
    fs::{File, OpenOptions},
    io::Write,
    path::PathBuf,
    sync::{Mutex, OnceLock},
    time::{Duration, Instant},
};

use tracing::{Event, Metadata, Subscriber, callsite::Identifier};
use tracing_subscriber::{
    EnvFilter, Layer, Registry,
    fmt::{
        MakeWriter,
        format::Writer as Text,
        time::{FormatTime, SystemTime},
    },
    layer::{Context, Filter, SubscriberExt},
    reload,
    util::SubscriberInitExt,
};

use crate::Error;

pub const LOG_FILTER: &str = "burrow=debug,iroh=info,warn";
pub const LOG_BYTES: u64 = 4 * 1024 * 1024;
pub const LOG_REPEATS: usize = 50;
pub const LOG_REPEAT_WINDOW: Duration = Duration::from_secs(10);

struct Target {
    path: PathBuf,
    file: File,
    size: u64,
}

static TARGET: Mutex<Option<Target>> = Mutex::new(None);
static FILTER: OnceLock<reload::Handle<EnvFilter, Registry>> = OnceLock::new();

fn open(path: PathBuf) -> std::io::Result<Target> {
    if let Some(folder) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
        std::fs::create_dir_all(folder)?;
    }
    let file = OpenOptions::new().create(true).append(true).open(&path)?;
    let size = file.metadata()?.len();
    Ok(Target { path, file, size })
}

fn older(path: &std::path::Path) -> PathBuf {
    let mut name = path.as_os_str().to_owned();
    name.push(".1");
    PathBuf::from(name)
}

pub fn set_log(path: Option<String>, filter: Option<String>) -> Result<(), Error> {
    let filter = filter.unwrap_or_else(|| LOG_FILTER.into());
    let parsed = EnvFilter::try_new(&filter).map_err(|e| Error::Refused(format!("not a log filter: {e}")))?;
    let target = path.map(|p| open(PathBuf::from(p))).transpose()?;
    *TARGET.lock().expect("log target") = target;
    match FILTER.get() {
        Some(handle) => handle.reload(parsed).map_err(|e| Error::Refused(e.to_string())),
        None => {
            let (layer, handle) = reload::Layer::new(parsed);
            let writer = tracing_subscriber::fmt::layer().with_ansi(false).with_writer(Writer).with_filter(Repeats::default());
            tracing_subscriber::registry()
                .with(layer)
                .with(writer)
                .try_init()
                .map_err(|_| Error::Refused("another logger is already installed in this process".into()))?;
            let _ = FILTER.set(handle);
            Ok(())
        }
    }
}

#[derive(Default)]
struct Repeats(Mutex<HashMap<Identifier, Window>>);

struct Window {
    start: Instant,
    seen: usize,
}

impl Repeats {
    fn admit(&self, metadata: &Metadata<'_>, now: Instant) -> bool {
        let mut windows = self.0.lock().expect("log repeats");
        let window = windows.entry(metadata.callsite()).or_insert(Window { start: now, seen: 0 });
        let mut left_out = 0;
        if now.duration_since(window.start) >= LOG_REPEAT_WINDOW {
            left_out = window.seen.saturating_sub(LOG_REPEATS);
            *window = Window { start: now, seen: 0 };
        }
        window.seen += 1;
        let (admitted, starts) = (window.seen <= LOG_REPEATS, window.seen == LOG_REPEATS + 1);
        drop(windows);
        let place = format!("{} ({}:{})", metadata.target(), metadata.file().unwrap_or("?"), metadata.line().unwrap_or(0));
        if left_out > 0 {
            note(&format!("{left_out} more lines from {place} were left out"));
        }
        if starts {
            note(&format!("{place} logged {LOG_REPEATS} lines in {} s; the rest of them are left out", LOG_REPEAT_WINDOW.as_secs()));
        }
        admitted
    }
}

impl<S: Subscriber> Filter<S> for Repeats {
    fn enabled(&self, _: &Metadata<'_>, _: &Context<'_, S>) -> bool {
        true
    }

    fn event_enabled(&self, event: &Event<'_>, _: &Context<'_, S>) -> bool {
        self.admit(event.metadata(), Instant::now())
    }
}

fn note(text: &str) {
    let mut line = String::new();
    let _ = SystemTime.format_time(&mut Text::new(&mut line));
    line.push_str("  NOTE burrow::log: ");
    line.push_str(text);
    line.push('\n');
    let _ = Line.write_all(line.as_bytes());
}

struct Writer;

struct Line;

impl<'a> MakeWriter<'a> for Writer {
    type Writer = Line;

    fn make_writer(&'a self) -> Self::Writer {
        Line
    }
}

impl Write for Line {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        let mut target = TARGET.lock().expect("log target");
        let Some(current) = target.as_mut() else { return Ok(bytes.len()) };
        if current.size + bytes.len() as u64 > LOG_BYTES {
            let path = current.path.clone();
            let _ = std::fs::rename(&path, older(&path));
            match open(path) {
                Ok(fresh) => *current = fresh,
                Err(_) => {
                    *target = None;
                    return Ok(bytes.len());
                }
            }
        }
        current.file.write_all(bytes)?;
        current.size += bytes.len() as u64;
        Ok(bytes.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        match TARGET.lock().expect("log target").as_mut() {
            Some(current) => current.file.flush(),
            None => Ok(()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_log_goes_to_its_file_and_rolls_over_to_one_older_file() {
        let folder = std::env::temp_dir()
            .join(format!("burrow-log-{}", crate::suite::random::<4>().iter().map(|b| format!("{b:02x}")).collect::<String>()));
        let path = folder.join("burrow.log");
        assert!(set_log(Some(path.to_string_lossy().into()), Some("not a = filter =".into())).is_err());
        set_log(Some(path.to_string_lossy().into()), Some("burrow=debug".into())).unwrap();
        tracing::debug!(target: "burrow", "a line worth keeping");
        tracing::trace!(target: "burrow", "a line below the level");
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(text.contains("a line worth keeping") && !text.contains("below the level"), "{text}");
        let long = "x".repeat(128 * 1024);
        for _ in 0..(LOG_BYTES / (128 * 1024) + 2) {
            tracing::debug!(target: "burrow", "{long}");
        }
        assert!(older(&path).exists(), "the full file moved aside");
        assert!(std::fs::metadata(&path).unwrap().len() <= LOG_BYTES);
        for at in 0..10 * LOG_REPEATS {
            tracing::warn!(target: "burrow", at, "the same failure again");
        }
        tracing::warn!(target: "burrow", "a different line");
        let text = std::fs::read_to_string(&path).unwrap();
        assert_eq!(text.matches("the same failure again").count(), LOG_REPEATS, "one line cannot flood the log");
        assert!(text.contains("the rest of them are left out") && text.contains("a different line"));
        set_log(None, None).unwrap();
        let before = std::fs::metadata(&path).unwrap().len();
        tracing::debug!(target: "burrow", "after logging was turned off");
        assert_eq!(std::fs::metadata(&path).unwrap().len(), before);
        let _ = std::fs::remove_dir_all(folder);
    }
}
