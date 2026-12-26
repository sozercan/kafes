//! The Windows service that keeps Tailcat running. It starts with Windows, before anybody signs
//! in, under an account of its own that can change nothing but the folder of the tunnel.

use std::fs;
use std::io::{BufRead as _, BufReader, Read};
use std::os::windows::io::AsRawHandle as _;
use std::os::windows::process::CommandExt as _;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::thread;
use std::time::Duration;

use windows::Win32::Foundation::{ERROR_CALL_NOT_IMPLEMENTED, HANDLE, NO_ERROR};
use windows::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
    SetInformationJobObject,
};
use windows::Win32::System::Services::{
    RegisterServiceCtrlHandlerExW, SERVICE_ACCEPT_SHUTDOWN, SERVICE_ACCEPT_STOP,
    SERVICE_CONTROL_INTERROGATE, SERVICE_CONTROL_SHUTDOWN, SERVICE_CONTROL_STOP, SERVICE_RUNNING,
    SERVICE_STATUS, SERVICE_STATUS_CURRENT_STATE, SERVICE_STOPPED, SERVICE_TABLE_ENTRYW,
    SERVICE_WIN32_OWN_PROCESS, SetServiceStatus, StartServiceCtrlDispatcherW,
};
use windows::Win32::System::Threading::CREATE_NO_WINDOW;
use windows::core::{PWSTR, w};
use windows_registry::LOCAL_MACHINE;

use crate::files::Files;
use crate::tunnel::{self, MacKey};
use crate::{NAME, Result, hosts};

const LOOK: Duration = Duration::from_millis(500);
const RETRY: Duration = Duration::from_secs(5);
/// The most Macs that can wait for an answer. Somebody with the pairing code can make up any number.
const MAX_WAITING: usize = 20;

static STOP: AtomicBool = AtomicBool::new(false);

/// Runs until Windows stops the service.
pub fn run() -> Result<()> {
    let table = [
        SERVICE_TABLE_ENTRYW {
            // Windows ignores the name of a service that has a process of its own.
            lpServiceName: PWSTR(w!("").as_ptr().cast_mut()),
            lpServiceProc: Some(service_main),
        },
        SERVICE_TABLE_ENTRYW::default(),
    ];
    // SAFETY: The table ends with an empty entry and outlives the call.
    unsafe { StartServiceCtrlDispatcherW(table.as_ptr()) }
        .map_err(|_| format!("Windows starts {NAME} with this argument."))?;
    Ok(())
}

extern "system" fn service_main(_count: u32, _arguments: *mut PWSTR) {
    // SAFETY: The handler needs no context.
    let Ok(handle) = (unsafe { RegisterServiceCtrlHandlerExW(w!(""), Some(control), None) }) else {
        return;
    };
    let report = |state: SERVICE_STATUS_CURRENT_STATE| {
        let status = SERVICE_STATUS {
            dwServiceType: SERVICE_WIN32_OWN_PROCESS,
            dwCurrentState: state,
            dwControlsAccepted: SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN,
            ..Default::default()
        };
        // SAFETY: The handle is of this service.
        let _ = unsafe { SetServiceStatus(handle, &status) };
    };
    report(SERVICE_RUNNING);
    if let Ok(files) = Files::new() {
        keep_open(&files);
    }
    report(SERVICE_STOPPED);
}

extern "system" fn control(
    control: u32,
    _event: u32,
    _data: *mut core::ffi::c_void,
    _context: *mut core::ffi::c_void,
) -> u32 {
    match control {
        SERVICE_CONTROL_STOP | SERVICE_CONTROL_SHUTDOWN => STOP.store(true, Ordering::Relaxed),
        SERVICE_CONTROL_INTERROGATE => {}
        _ => return ERROR_CALL_NOT_IMPLEMENTED.0,
    }
    NO_ERROR.0
}

fn keep_open(files: &Files) {
    let stopped = || STOP.load(Ordering::Relaxed);
    while !stopped() {
        if let Err(error) = serve(files) {
            let _ = Files::replace(&files.problem, &error.to_string());
            // Often there is no network yet.
            let mut waited = Duration::ZERO;
            while waited < RETRY && !stopped() {
                thread::sleep(LOOK);
                waited += LOOK;
            }
        }
    }
}

enum Event {
    Address(String),
    Refused(MacKey),
}

/// Runs Tailcat until the service stops or the allowed Macs change.
fn serve(files: &Files) -> Result<()> {
    if !fs::read(&files.hosts).is_ok_and(|file| hosts::names_this_pc(&file)) {
        return Err(
            "The hosts file of Windows has no safe entry for localhost. Open KafesHelperSetup.exe again.".into(),
        );
    }
    if !files.identity.exists() {
        // A fixed relay region keeps the address the same from now on.
        let made = tailcat(files)
            .args(["genkey", "--key=kafes", "--fixed-region"])
            .output()?;
        if !made.status.success() {
            return Err(last_line(&made.stderr).into());
        }
    }
    let allowed = files.allowed()?;
    let mut child = tailcat(files)
        // Only its detailed log names the Macs it turns away.
        .args(["--json", "--verbose", "serve", "--key=kafes"])
        .arg(format!("--allow={}", tunnel::allowance(&allowed)))
        .arg(remote_desktop_port().to_string())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    // Tailcat ends with this process, however that ends.
    let job = end_with_us(&child);
    let result = follow(files, &mut child, &allowed);
    let _ = child.kill();
    let _ = child.wait();
    drop(job);
    result
}

fn follow(files: &Files, child: &mut Child, allowed: &[MacKey]) -> Result<()> {
    let (events, received) = mpsc::channel();
    let addresses = events.clone();
    read_lines(child.stdout.take(), move |line| {
        if let Some(address) = tunnel::address(line) {
            let _ = addresses.send(Event::Address(address));
        }
    });
    let log = read_lines(child.stderr.take(), move |line| {
        if let Some(key) = tunnel::refused(line) {
            let _ = events.send(Event::Refused(key));
        }
    });
    let mut waiting = Vec::new();
    Files::replace(&files.waiting, "")?;
    loop {
        match received.recv_timeout(LOOK) {
            Ok(Event::Address(address)) => {
                Files::replace(&files.address, &address)?;
                let _ = fs::remove_file(&files.problem);
            }
            // The same Mac can try many times.
            Ok(Event::Refused(key)) if waiting.contains(&key) || waiting.len() == MAX_WAITING => {}
            Ok(Event::Refused(key)) => {
                waiting.push(key);
                Files::replace(&files.waiting, &tunnel::list(&waiting))?;
            }
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => thread::sleep(LOOK),
        }
        let changed = files.allowed().is_ok_and(|now| now != allowed);
        if changed || STOP.load(Ordering::Relaxed) {
            return Ok(());
        }
        if child.try_wait()?.is_some() {
            let last = log.and_then(|log| log.join().ok()).unwrap_or_default();
            return Err(last.into());
        }
    }
}

/// Calls `each` with every line, and returns the last one that has no address in it.
fn read_lines(
    stream: Option<impl Read + Send + 'static>,
    each: impl Fn(&str) + Send + 'static,
) -> Option<thread::JoinHandle<String>> {
    let stream = stream?;
    Some(thread::spawn(move || {
        let mut last = String::new();
        for line in BufReader::new(stream).lines().map_while(Result::ok) {
            each(&line);
            if !line.contains("listening") {
                last = line;
            }
        }
        last
    }))
}

fn last_line(output: &[u8]) -> String {
    let output = String::from_utf8_lossy(output);
    output.lines().next_back().unwrap_or_default().to_owned()
}

fn tailcat(files: &Files) -> Command {
    let mut command = Command::new(&files.tailcat);
    command
        // It keeps its key and what it knows of relays there.
        .env("APPDATA", &files.tunnel)
        .env("LOCALAPPDATA", &files.tunnel)
        .current_dir(&files.tunnel)
        .stdin(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW.0);
    command
}

pub fn remote_desktop_port() -> u32 {
    LOCAL_MACHINE
        .open(r"SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp")
        .and_then(|key| key.get_u32("PortNumber"))
        .unwrap_or(3389)
}

struct Job(HANDLE);

impl Drop for Job {
    fn drop(&mut self) {
        // SAFETY: The handle is ours.
        let _ = unsafe { windows::Win32::Foundation::CloseHandle(self.0) };
    }
}

fn end_with_us(child: &Child) -> Option<Job> {
    let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    // SAFETY: The handles are valid, and Windows copies the limits.
    unsafe {
        let job = Job(CreateJobObjectW(None, None).ok()?);
        SetInformationJobObject(
            job.0,
            JobObjectExtendedLimitInformation,
            (&raw const limits).cast(),
            size_of_val(&limits) as u32,
        )
        .ok()?;
        AssignProcessToJobObject(job.0, HANDLE(child.as_raw_handle())).ok()?;
        Some(job)
    }
}
