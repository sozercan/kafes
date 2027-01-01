//! Where an installed copy keeps everything. Only administrators can change Program Files, so
//! nobody else gets to choose what the service runs or which Macs it allows.

use std::path::{Path, PathBuf};
use std::{fs, io};

use windows::Win32::System::Com::CoTaskMemFree;
use windows::Win32::UI::Shell::{
    FOLDERID_ProgramFiles, FOLDERID_System, KF_FLAG_DEFAULT, SHGetKnownFolderPath,
};
use windows::core::GUID;

use crate::tunnel::{self, MacKey};
use crate::{NAME, Result};

pub struct Files {
    pub folder: PathBuf,
    pub program: PathBuf,
    pub tailcat: PathBuf,
    /// Kafes starts it from here.
    pub helper: PathBuf,
    /// The keys of the Macs that may connect, one per line.
    pub allowed: PathBuf,
    /// The service writes only here.
    pub tunnel: PathBuf,
    pub address: PathBuf,
    /// The keys of the Macs that tried to connect, one per line.
    pub waiting: PathBuf,
    /// Why there is no tunnel.
    pub problem: PathBuf,
    pub identity: PathBuf,
    /// The hosts file of Windows.
    pub hosts: PathBuf,
}

impl Files {
    pub fn new() -> Result<Self> {
        let folder = known_folder(&FOLDERID_ProgramFiles)?.join(NAME);
        let tunnel = folder.join("Tunnel");
        Ok(Self {
            program: folder.join(format!("{NAME}.exe")),
            tailcat: folder.join("tailcat.exe"),
            helper: folder.join("KafesHelper.exe"),
            allowed: folder.join("allowed-macs.txt"),
            address: tunnel.join("address.txt"),
            waiting: tunnel.join("waiting.txt"),
            problem: tunnel.join("problem.txt"),
            identity: tunnel.join(r"tailcat\keys\kafes.private.json"),
            hosts: known_folder(&FOLDERID_System)?.join(r"drivers\etc\hosts"),
            folder,
            tunnel,
        })
    }

    pub fn allowed(&self) -> io::Result<Vec<MacKey>> {
        match fs::read_to_string(&self.allowed) {
            Ok(text) => Ok(tunnel::keys(&text)),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
            Err(error) => Err(error),
        }
    }

    /// Waits until no other window has the lock. It ends with the file.
    pub fn lock(&self, name: &str) -> io::Result<fs::File> {
        let file = fs::File::create(self.folder.join(name))?;
        file.lock()?;
        Ok(file)
    }

    /// Another window may add or remove Macs too.
    pub fn change_allowed(&self, change: impl FnOnce(&mut Vec<MacKey>)) -> io::Result<()> {
        let _lock = self.lock("allowed-macs.lock")?;
        let mut allowed = self.allowed()?;
        change(&mut allowed);
        Self::replace(&self.allowed, &tunnel::list(&allowed))
    }

    pub fn allow(&self, key: MacKey) -> io::Result<()> {
        self.change_allowed(|allowed| {
            if !allowed.contains(&key) {
                allowed.push(key);
            }
        })
    }

    /// Nobody reads half of a new file.
    pub fn replace(path: &Path, text: &str) -> io::Result<()> {
        let new = path.with_extension("new");
        fs::write(&new, text)?;
        fs::rename(new, path)
    }
}

pub fn known_folder(id: &GUID) -> Result<PathBuf> {
    // SAFETY: Windows allocates the path, which ends with a null.
    unsafe {
        let path = SHGetKnownFolderPath(id, KF_FLAG_DEFAULT, None)?;
        let text = path.to_string();
        CoTaskMemFree(Some(path.as_ptr().cast()));
        Ok(PathBuf::from(text?))
    }
}
