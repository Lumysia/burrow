use std::{
    path::{Path, PathBuf},
    sync::Arc,
};

use burrow::app::{BurrowStorage, FolderStorage};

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

    pub fn storage(&self) -> Arc<dyn BurrowStorage> {
        Arc::new(FolderStorage::new(&self.0))
    }
}
