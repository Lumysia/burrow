use std::{
    io::{self, Write},
    path::{Path, PathBuf},
};

use burrow::{Device, Identity, Saved};

pub struct Folder(pub PathBuf);

impl Folder {
    pub fn open(path: &str) -> Result<Self, String> {
        let mut builder = std::fs::DirBuilder::new();
        builder.recursive(true);
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
        builder.create(path).map_err(|e| format!("{path}: {e}"))?;
        #[cfg(unix)]
        std::fs::set_permissions(path, std::os::unix::fs::PermissionsExt::from_mode(0o700)).map_err(|e| format!("{path}: {e}"))?;
        Ok(Self(PathBuf::from(path)))
    }

    pub fn path(&self) -> &Path {
        &self.0
    }

    pub fn socket(&self) -> PathBuf {
        self.0.join("socket")
    }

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

    pub fn keep_room(&self, name: &str, secret: &[u8; 32], members: &[burrow::Member]) {
        let room = serde_json::json!({ "name": name, "secret": data_encoding::HEXLOWER.encode(secret), "members": members });
        if let Err(error) = self.write("room", room.to_string().as_bytes()) {
            eprintln!("could not keep the room: {error}");
        }
    }

    pub fn hosted_room(&self) -> Option<(String, [u8; 32], Vec<burrow::Member>)> {
        let room: serde_json::Value = serde_json::from_slice(&self.read("room")?).ok()?;
        let secret = data_encoding::HEXLOWER.decode(room["secret"].as_str()?.as_bytes()).ok()?.try_into().ok()?;
        let members = serde_json::from_value(room["members"].clone()).ok()?;
        Some((room["name"].as_str()?.to_string(), secret, members))
    }

    pub fn forget_room(&self) {
        let _ = std::fs::remove_file(self.0.join("room"));
    }

    pub fn device(&self) -> Result<Device, String> {
        let bytes = self.read("device").ok_or("this folder has no device key")?;
        Device::from_bytes(&bytes).map_err(|_| "the device file does not read".to_string())
    }

    pub fn new_device(&self) -> Result<Device, String> {
        if self.read("device").is_some() {
            return self.device();
        }
        let device = Device::generate();
        self.write("device", &device.to_bytes()).map_err(|e| e.to_string())?;
        Ok(device)
    }

    pub fn identity(&self) -> Result<Option<Identity>, String> {
        self.load("root", |bytes| <[u8; 32]>::try_from(bytes).ok().map(|root| Identity::from_root(&root)))
    }

    pub fn keep_identity(&self, identity: &Identity) -> Result<(), String> {
        self.write("root", identity.root()).map_err(|e| e.to_string())
    }

    pub fn forget_identity(&self) -> Result<(), String> {
        match std::fs::remove_file(self.0.join("root")) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error.to_string()),
            _ => Ok(()),
        }
    }

    pub fn saved(&self) -> Result<Option<Saved>, String> {
        self.load("state", |b| Saved::from_bytes(b).ok())
    }

    pub fn save(&self, saved: &Saved) -> Result<(), String> {
        self.write("state", &saved.to_bytes()).map_err(|e| e.to_string())
    }

    pub fn save_bytes(&self, bytes: &[u8]) -> Result<(), String> {
        self.write("state", bytes).map_err(|e| e.to_string())
    }

    pub fn linked(&self) -> Result<bool, String> {
        Ok(self.saved()?.is_some_and(|saved| saved.list.is_some()))
    }
}
