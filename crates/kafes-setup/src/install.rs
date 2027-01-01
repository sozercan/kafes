//! Puts Kafes Helper on the PC, and takes it off again.

use std::io::{ErrorKind, Write as _};
use std::os::windows::fs::OpenOptionsExt as _;
use std::path::Path;
use std::time::{Duration, Instant};
use std::{env, fs, thread};

use windows::Win32::Foundation::{ERROR_FILE_NOT_FOUND, ERROR_SERVICE_DOES_NOT_EXIST, HLOCAL};
use windows::Win32::Security::Authorization::{
    ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
};
use windows::Win32::Security::{
    DACL_SECURITY_INFORMATION, LookupAccountNameW, PROTECTED_DACL_SECURITY_INFORMATION,
    PSECURITY_DESCRIPTOR, PSID, SID_NAME_USE, SetFileSecurityW,
};
use windows::Win32::Storage::FileSystem::{
    FILE_FLAG_DELETE_ON_CLOSE, MOVEFILE_DELAY_UNTIL_REBOOT, MoveFileExW,
};
use windows::Win32::System::Com::{
    CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED, CoCreateInstance, CoInitializeEx, IPersistFile,
};
use windows::Win32::System::Services::{
    ChangeServiceConfig2W, ChangeServiceConfigW, ControlService, CreateServiceW, DeleteService,
    OpenSCManagerW, OpenServiceW, QueryServiceStatus, SC_ACTION, SC_ACTION_RESTART, SC_HANDLE,
    SC_MANAGER_ALL_ACCESS, SERVICE_ALL_ACCESS, SERVICE_AUTO_START, SERVICE_CONFIG_DESCRIPTION,
    SERVICE_CONFIG_FAILURE_ACTIONS, SERVICE_CONFIG_REQUIRED_PRIVILEGES_INFO, SERVICE_CONTROL_STOP,
    SERVICE_DESCRIPTIONW, SERVICE_ERROR_NORMAL, SERVICE_FAILURE_ACTIONSW,
    SERVICE_REQUIRED_PRIVILEGES_INFOW, SERVICE_RUNNING, SERVICE_STATUS, SERVICE_STOPPED,
    SERVICE_WIN32_OWN_PROCESS, StartServiceW,
};
use windows::Win32::UI::Shell::{
    FOLDERID_CommonPrograms, FOLDERID_Windows, IShellLinkW, ShellLink,
};
use windows::core::{HSTRING, Interface as _, Owned, PCWSTR, PWSTR, w};
use windows_registry::{Key, LOCAL_MACHINE};

use crate::files::{Files, known_folder};
use crate::{NAME, Result, hosts};

const SERVICE: &str = "KafesTunnel";
const ACCOUNT: &str = r"NT SERVICE\KafesTunnel";

/// The Tailcat server, as gzip made it.
static TAILCAT: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/tailcat.exe.gz"));
/// What Kafes starts in the session of its user.
static HELPER: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/KafesHelper.exe"));
static LICENSE: &str = include_str!("../TAILCAT-LICENSE");

const ALLOW_LIST: &str =
    r"SOFTWARE\Microsoft\Windows NT\CurrentVersion\Terminal Server\TSAppAllowList";
const POLICY: &str = r"SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services";
const TERMINAL_SERVER: &str = r"SYSTEM\CurrentControlSet\Control\Terminal Server";
const UNINSTALL: &str = r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Kafes Helper";
/// Says in the uninstall entry which of the settings Kafes Helper changed, one bit for each. The
/// entry also has the old value of those that had one, under their own names.
const CHANGED: &str = "ChangedSettings";

/// Lets Remote Desktop start any single program, as windows/setup.ps1 does.
const SETTINGS: [(&str, &str); 2] = [
    (ALLOW_LIST, "fDisabledAllowList"),
    (POLICY, "fAllowUnlistedRemotePrograms"),
];

pub fn is_installed() -> bool {
    Files::new().is_ok_and(|files| files.program.exists()) && LOCAL_MACHINE.open(UNINSTALL).is_ok()
}

const SETUP_LOCK: &str = "setup.lock";

/// Keep the same lock file until the last waiting installer or uninstaller closes it.
fn setup_lock(files: &Files) -> Result<fs::File> {
    fs::create_dir_all(&files.folder)?;
    let file = fs::File::options()
        .write(true)
        .create(true)
        .truncate(false)
        .custom_flags(FILE_FLAG_DELETE_ON_CLOSE.0)
        .open(files.folder.join(SETUP_LOCK))?;
    file.lock()?;
    Ok(file)
}

/// Installs this copy over any other one. The address and the allowed Macs stay.
pub fn install() -> Result<()> {
    let edition = LOCAL_MACHINE
        .open(r"SOFTWARE\Microsoft\Windows NT\CurrentVersion")?
        .get_string("EditionID")?;
    if edition.starts_with("Core") {
        return Err("Windows Home does not accept Remote Desktop connections. Kafes needs Windows Pro, Enterprise or Education.".into());
    }
    let tailcat = unpack(TAILCAT)
        .filter(|_| !HELPER.is_empty())
        .ok_or("This copy of Kafes Helper is incomplete. Download it again.")?;
    let files = Files::new()?;
    let services = Services::open()?;
    let _lock = setup_lock(&files)?;
    // Write the new programs before the tunnel of an old version stops.
    let program = fs::read(env::current_exe()?)?;
    for (path, content) in [
        (&files.tailcat, tailcat),
        (&files.program, program),
        (&files.helper, HELPER.to_vec()),
    ] {
        fs::write(path.with_extension("new"), content)?;
    }
    let existing = services.find()?;
    let mut restart = false;
    if let Some(service) = &existing {
        restart = service.state()?.dwCurrentState != SERVICE_STOPPED;
        service.stop()?;
        // The next tunnel writes it again once it is open, which `pairing-code` waits for.
        let _ = fs::remove_file(&files.address);
        // What stopped the old tunnel says nothing about the next one.
        let _ = fs::remove_file(&files.problem);
    }
    let result = set_up(&files, &services);
    // After a failed update, the PC may only be in reach through this tunnel.
    if result.is_err()
        && restart
        && let Some(service) = existing
    {
        let _ = service.start();
    }
    result
}

fn set_up(files: &Files, services: &Services) -> Result<()> {
    swap(&files.tailcat)?;
    swap(&files.program)?;
    swap(&files.helper)?;
    fs::write(files.folder.join("Tailcat-LICENSE.txt"), LICENSE)?;

    // From here on, people can remove what a failed installation leaves.
    let entry = LOCAL_MACHINE.create(UNINSTALL)?;
    let program = files.program.display();
    entry.set_string("DisplayName", NAME)?;
    entry.set_string(
        "DisplayVersion",
        option_env!("KAFES_VERSION").unwrap_or("0.0.0"),
    )?;
    entry.set_string("DisplayIcon", program.to_string())?;
    entry.set_string("Publisher", "Kafes")?;
    entry.set_string("URLInfoAbout", "https://github.com/sozercan/kafes")?;
    entry.set_string("InstallLocation", files.folder.display().to_string())?;
    entry.set_string("UninstallString", format!("\"{program}\" uninstall"))?;
    entry.set_string(
        "QuietUninstallString",
        format!("\"{program}\" uninstall --quiet"),
    )?;
    entry.set_u32("NoModify", 1)?;
    entry.set_u32("NoRepair", 1)?;

    let (service, created) = services.create(&files.program)?;
    let start = || {
        service.configure()?;
        fs::create_dir_all(&files.tunnel)?;
        protect(&files.tunnel)?;
        name_this_pc(&files.hosts)?;
        allow_single_programs(&entry)?;
        shortcut(&files.program)?;
        service.start()
    };
    start().inspect_err(|_| {
        if created {
            // Do not start an incomplete installation at the next boot.
            // SAFETY: The handle is open.
            let _ = unsafe { DeleteService(*service.0) };
        }
    })
}

/// Removes everything but Remote Desktop itself, which something else may need by now.
pub fn uninstall() -> Result<()> {
    let files = Files::new()?;
    let services = Services::open()?;
    let lock = setup_lock(&files)?;
    if let Some(service) = services.find()? {
        service.stop()?;
        // SAFETY: The handle is open.
        unsafe { DeleteService(*service.0) }?;
    }
    restore_settings()?;
    restore_hosts(&files.hosts)?;
    // This program and its entry in Settings go last, so that people can try again.
    if files.folder.exists() {
        for entry in fs::read_dir(&files.folder)? {
            let path = entry?.path();
            if path.is_dir() {
                fs::remove_dir_all(path)?;
            } else if path != files.program && path != files.folder.join(SETUP_LOCK) {
                discard(&path)?;
            }
        }
    }
    let _ = fs::remove_file(shortcut_path()?);
    discard(&files.program)?;
    let _ = LOCAL_MACHINE.remove_tree(UNINSTALL);
    drop(lock);
    let _ = fs::remove_dir(&files.folder);
    Ok(())
}

/// Puts the new program in place, or leaves the old one there.
fn swap(path: &Path) -> Result<()> {
    let old = path.with_extension("old");
    discard(&old)?;
    if path.exists() {
        fs::rename(path, &old)?;
    }
    if let Err(error) = fs::rename(path.with_extension("new"), path) {
        let _ = fs::rename(&old, path);
        return Err(error.into());
    }
    // A window of the old version may still run.
    discard(&old)
}

/// Windows cannot delete a program that runs, but it can move it away and delete it later. The
/// path is then free for another one.
fn discard(path: &Path) -> Result<()> {
    if !path.exists() || fs::remove_file(path).is_ok() {
        return Ok(());
    }
    let temporary = known_folder(&FOLDERID_Windows)?.join("Temp");
    let old = (0..)
        .map(|number| temporary.join(format!("Kafes-Helper-{number}.old")))
        .find(|old| !old.exists())
        .ok_or("There is no free name")?;
    fs::rename(path, &old)?;
    // SAFETY: The path ends with a null.
    let _ = unsafe {
        MoveFileExW(
            &HSTRING::from(old.as_path()),
            PCWSTR::null(),
            MOVEFILE_DELAY_UNTIL_REBOOT,
        )
    };
    Ok(())
}

/// `gzip -n` writes ten bytes before the data, and a checksum and the size after it.
fn unpack(packed: &[u8]) -> Option<Vec<u8>> {
    let data = packed.get(10..packed.len().checked_sub(8)?)?;
    let size = u32::from_le_bytes(packed.last_chunk()?.to_owned());
    let program = miniz_oxide::inflate::decompress_to_vec(data).ok()?;
    (u32::try_from(program.len()) == Ok(size)).then_some(program)
}

/// Turns on Remote Desktop, but not its firewall rules, as Tailcat connects from this PC.
/// The entry gets to know what was there before it changes. An update keeps what it knows.
fn allow_single_programs(entry: &Key) -> Result<()> {
    let mut changed = entry.get_u32(CHANGED).unwrap_or_default();
    for (index, (path, name)) in SETTINGS.into_iter().enumerate() {
        let key = LOCAL_MACHINE.create(path)?;
        let old = key.get_u32(name);
        if old == Ok(1) {
            continue;
        }
        if changed & 1 << index == 0 {
            if let Ok(old) = old {
                entry.set_u32(name, old)?;
            }
            changed |= 1 << index;
            entry.set_u32(CHANGED, changed)?;
        }
        key.set_u32(name, 1)?;
    }
    LOCAL_MACHINE
        .create(TERMINAL_SERVER)?
        .set_u32("fDenyTSConnections", 0)?;
    Ok(())
}

/// The service does not start Tailcat without this.
fn name_this_pc(path: &Path) -> Result<()> {
    let mut file = read_hosts(path)?;
    if hosts::names_this_pc(&file) {
        return Ok(());
    }
    let addition = hosts::addition(&file);
    file.extend(addition.as_bytes());
    if !hosts::names_this_pc(&file) {
        return Err(format!(
            "{} says that localhost is another computer. Remove that line, then try again.",
            path.display()
        )
        .into());
    }
    let mut file = fs::File::options().append(true).create(true).open(path)?;
    Ok(file.write_all(addition.as_bytes())?)
}

fn restore_hosts(path: &Path) -> Result<()> {
    let file = read_hosts(path)?;
    let old = hosts::removal(&file);
    if old != file {
        fs::write(path, old)?;
    }
    Ok(())
}

fn read_hosts(path: &Path) -> Result<Vec<u8>> {
    match fs::read(path) {
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(Vec::new()),
        file => Ok(file?),
    }
}

fn restore_settings() -> Result<()> {
    // A failed installation can end before it has an entry.
    let Ok(entry) = LOCAL_MACHINE.open(UNINSTALL) else {
        return Ok(());
    };
    let changed = entry.get_u32(CHANGED).unwrap_or_default();
    for (index, (path, name)) in SETTINGS.into_iter().enumerate() {
        if changed & 1 << index == 0 {
            continue;
        }
        let key = LOCAL_MACHINE.options().read().write().open(path);
        let restored = key.and_then(|key| match entry.get_u32(name) {
            Ok(old) => key.set_u32(name, old),
            Err(_) => key.remove_value(name),
        });
        match restored {
            Err(error) if error.code() != ERROR_FILE_NOT_FOUND.to_hresult() => {
                return Err(error.into());
            }
            _ => {}
        }
    }
    Ok(())
}

/// The folder has the private key and the address of the tunnel. Nobody but administrators and
/// the service gets to see them.
fn protect(path: &Path) -> Result<()> {
    let service = sid(ACCOUNT)?;
    let rules = format!("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1301bf;;;{service})");
    let mut descriptor = PSECURITY_DESCRIPTOR::default();
    // SAFETY: Windows allocates the descriptor, which is freed after its only use.
    unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            &HSTRING::from(rules),
            SDDL_REVISION_1,
            &mut descriptor,
            None,
        )?;
        let _descriptor = Owned::new(HLOCAL(descriptor.0));
        SetFileSecurityW(
            &HSTRING::from(path),
            DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
            descriptor,
        )
        .ok()?;
        Ok(())
    }
}

fn sid(account: &str) -> Result<String> {
    let mut sid = [0_u32; 32];
    let mut size = size_of_val(&sid) as u32;
    let mut domain = [0_u16; 256];
    let mut length = domain.len() as u32;
    let mut kind = SID_NAME_USE::default();
    let id = PSID(sid.as_mut_ptr().cast());
    let mut text = PWSTR::null();
    // SAFETY: The buffers have the sizes that Windows is told.
    unsafe {
        LookupAccountNameW(
            None,
            &HSTRING::from(account),
            Some(id),
            &mut size,
            Some(PWSTR(domain.as_mut_ptr())),
            &mut length,
            &mut kind,
        )?;
        ConvertSidToStringSidW(id, &mut text)?;
        let _text = Owned::new(HLOCAL(text.0.cast()));
        Ok(text.to_string()?)
    }
}

fn shortcut_path() -> Result<std::path::PathBuf> {
    Ok(known_folder(&FOLDERID_CommonPrograms)?.join(format!("{NAME}.lnk")))
}

fn shortcut(program: &Path) -> Result<()> {
    // SAFETY: The strings end with a null and outlive the calls.
    unsafe {
        let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
        let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)?;
        link.SetPath(&HSTRING::from(program))?;
        link.SetDescription(w!("Lets your Mac reach this PC"))?;
        let file: IPersistFile = link.cast()?;
        file.Save(&HSTRING::from(shortcut_path()?.as_path()), true)?;
    }
    Ok(())
}

struct Services(Owned<SC_HANDLE>);
struct Service(Owned<SC_HANDLE>);

impl Services {
    fn open() -> Result<Self> {
        // SAFETY: The call has no other requirements.
        Ok(Self(unsafe {
            Owned::new(OpenSCManagerW(None, None, SC_MANAGER_ALL_ACCESS)?)
        }))
    }

    fn find(&self) -> Result<Option<Service>> {
        // SAFETY: The manager is open and the returned handle belongs to us.
        match unsafe {
            OpenServiceW(*self.0, &HSTRING::from(SERVICE), SERVICE_ALL_ACCESS)
                .map(|handle| Owned::new(handle))
        } {
            Ok(handle) => Ok(Some(Service(handle))),
            Err(error) if error.code() == ERROR_SERVICE_DOES_NOT_EXIST.to_hresult() => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    fn create(&self, program: &Path) -> Result<(Service, bool)> {
        let command = HSTRING::from(format!("\"{}\" service", program.display()));
        let existing = self.find()?;
        let created = existing.is_none();
        let service = match existing {
            Some(service) => {
                // SAFETY: The handle is open and the strings outlive the call.
                unsafe {
                    ChangeServiceConfigW(
                        *service.0,
                        SERVICE_WIN32_OWN_PROCESS,
                        SERVICE_AUTO_START,
                        SERVICE_ERROR_NORMAL,
                        &command,
                        None,
                        None,
                        None,
                        &HSTRING::from(ACCOUNT),
                        None,
                        None,
                    )
                }?;
                service
            }
            // SAFETY: The handle is open and the strings outlive the call.
            None => Service(unsafe {
                Owned::new(CreateServiceW(
                    *self.0,
                    &HSTRING::from(SERVICE),
                    w!("Kafes tunnel"),
                    SERVICE_ALL_ACCESS,
                    SERVICE_WIN32_OWN_PROCESS,
                    SERVICE_AUTO_START,
                    SERVICE_ERROR_NORMAL,
                    &command,
                    None,
                    None,
                    None,
                    &HSTRING::from(ACCOUNT),
                    None,
                )?)
            }),
        };
        Ok((service, created))
    }
}

impl Service {
    fn configure(&self) -> Result<()> {
        let mut text: Vec<u16> = "Lets the Macs that you allow in Kafes Helper reach this PC.\0"
            .encode_utf16()
            .collect();
        let description = SERVICE_DESCRIPTIONW {
            lpDescription: PWSTR(text.as_mut_ptr()),
        };
        // The only privilege that a program cannot do without. The list ends with two nulls.
        let mut names: Vec<u16> = "SeChangeNotifyPrivilege\0\0".encode_utf16().collect();
        let privileges = SERVICE_REQUIRED_PRIVILEGES_INFOW {
            pmszRequiredPrivileges: PWSTR(names.as_mut_ptr()),
        };
        let mut restart = [SC_ACTION {
            Type: SC_ACTION_RESTART,
            Delay: 5000,
        }];
        let failure = SERVICE_FAILURE_ACTIONSW {
            dwResetPeriod: 86400,
            cActions: 1,
            lpsaActions: restart.as_mut_ptr(),
            ..Default::default()
        };
        // SAFETY: Windows copies the structures and what they point to.
        unsafe {
            ChangeServiceConfig2W(
                *self.0,
                SERVICE_CONFIG_DESCRIPTION,
                Some((&raw const description).cast()),
            )?;
            ChangeServiceConfig2W(
                *self.0,
                SERVICE_CONFIG_REQUIRED_PRIVILEGES_INFO,
                Some((&raw const privileges).cast()),
            )?;
            ChangeServiceConfig2W(
                *self.0,
                SERVICE_CONFIG_FAILURE_ACTIONS,
                Some((&raw const failure).cast()),
            )?;
        }
        Ok(())
    }

    fn start(&self) -> Result<()> {
        // SAFETY: The handle is open.
        Ok(unsafe { StartServiceW(*self.0, None) }?)
    }

    fn state(&self) -> Result<SERVICE_STATUS> {
        let mut status = SERVICE_STATUS::default();
        // SAFETY: The handle is open.
        unsafe { QueryServiceStatus(*self.0, &mut status) }?;
        Ok(status)
    }

    fn stop(&self) -> Result<()> {
        let deadline = Instant::now() + Duration::from_secs(20);
        let mut asked = false;
        loop {
            match self.state()?.dwCurrentState {
                SERVICE_STOPPED => return Ok(()),
                // Windows refuses this while the service still starts.
                SERVICE_RUNNING if !asked => {
                    let mut status = SERVICE_STATUS::default();
                    // SAFETY: The handle is open.
                    asked = unsafe { ControlService(*self.0, SERVICE_CONTROL_STOP, &mut status) }
                        .is_ok();
                }
                _ => {}
            }
            if Instant::now() > deadline {
                return Err("The tunnel does not stop. Restart the PC and try again.".into());
            }
            thread::sleep(Duration::from_millis(200));
        }
    }
}
