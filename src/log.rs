use std::{
    fs::{File, OpenOptions},
    io::Write,
    path::PathBuf,
    sync::{Mutex, OnceLock},
};

use tracing_subscriber::{EnvFilter, Registry, fmt::MakeWriter, layer::SubscriberExt, reload, util::SubscriberInitExt};

use crate::Error;

pub const LOG_FILTER: &str = "burrow=debug,iroh=info,warn";
pub const LOG_BYTES: u64 = 4 * 1024 * 1024;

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
            let writer = tracing_subscriber::fmt::layer().with_ansi(false).with_writer(Writer);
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
        let long = "x".repeat(64 * 1024);
        for _ in 0..(LOG_BYTES / (64 * 1024) + 2) {
            tracing::debug!(target: "burrow", "{long}");
        }
        assert!(older(&path).exists(), "the full file moved aside");
        assert!(std::fs::metadata(&path).unwrap().len() <= LOG_BYTES);
        set_log(None, None).unwrap();
        let before = std::fs::metadata(&path).unwrap().len();
        tracing::debug!(target: "burrow", "after logging was turned off");
        assert_eq!(std::fs::metadata(&path).unwrap().len(), before);
        let _ = std::fs::remove_dir_all(folder);
    }
}
