//! What people see. Windows draws its own dialogs, so they follow its theme, text size, keyboard
//! and screen readers.

use std::cell::{Cell, RefCell};
use std::fs;

use windows::Win32::Foundation::{ERROR_CANCELLED, HANDLE, HWND, LPARAM, S_FALSE, S_OK, WPARAM};
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, OpenClipboard, RegisterClipboardFormatW, SetClipboardData,
};
use windows::Win32::System::Memory::{
    GMEM_MOVEABLE, GMEM_ZEROINIT, GlobalAlloc, GlobalLock, GlobalUnlock,
};
use windows::Win32::System::Ole::CF_UNICODETEXT;
use windows::Win32::System::RemoteDesktop::{
    ProcessIdToSessionId, WTS_CURRENT_SESSION, WTSFreeMemory, WTSQuerySessionInformationW,
    WTSUserName,
};
use windows::Win32::System::Shutdown::{EWX_LOGOFF, ExitWindowsEx, SHTDN_REASON_FLAG_PLANNED};
use windows::Win32::System::Threading::GetCurrentProcessId;
use windows::Win32::UI::Controls::{
    TASKDIALOG_BUTTON, TASKDIALOG_ELEMENTS, TASKDIALOG_NOTIFICATIONS, TASKDIALOGCONFIG,
    TASKDIALOGCONFIG_0, TD_INFORMATION_ICON, TD_SHIELD_ICON, TD_WARNING_ICON, TDE_CONTENT,
    TDE_MAIN_INSTRUCTION, TDF_ALLOW_DIALOG_CANCELLATION, TDF_CALLBACK_TIMER, TDF_CAN_BE_MINIMIZED,
    TDF_SIZE_TO_CONTENT, TDM_ENABLE_BUTTON, TDM_SET_ELEMENT_TEXT, TDN_BUTTON_CLICKED, TDN_CREATED,
    TDN_TIMER, TaskDialogIndirect,
};
use windows::Win32::UI::Shell::{IsUserAnAdmin, SHELLEXECUTEINFOW, ShellExecuteExW};
use windows::Win32::UI::WindowsAndMessaging::{
    IDCANCEL, SW_SHOWNORMAL, SendMessageW, SetForegroundWindow,
};
use windows::core::{Error, HRESULT, HSTRING, Owned, PCWSTR, PWSTR, w};
use windows_registry::LOCAL_MACHINE;

use crate::files::Files;
use crate::install;
use crate::tunnel::{self, MacKey};
use crate::{NAME, Result, service};

const PROCEED: i32 = 100;
const COPY: i32 = 101;
const FORGET: i32 = 102;
const SIGN_OUT: i32 = 103;

pub fn is_administrator() -> bool {
    // SAFETY: The call has no requirements.
    unsafe { IsUserAnAdmin() }.as_bool()
}

/// Opens this program again after Windows asked for permission.
pub fn open_as_administrator(argument: &str) -> Result<()> {
    let program = HSTRING::from(std::env::current_exe()?.as_path());
    let argument = HSTRING::from(argument);
    let mut request = SHELLEXECUTEINFOW {
        cbSize: size_of::<SHELLEXECUTEINFOW>() as u32,
        lpVerb: w!("runas"),
        lpFile: PCWSTR(program.as_ptr()),
        lpParameters: PCWSTR(argument.as_ptr()),
        nShow: SW_SHOWNORMAL.0,
        ..Default::default()
    };
    // SAFETY: The strings end with a null and outlive the call.
    match unsafe { ShellExecuteExW(&mut request) } {
        Err(error) if error.code() != ERROR_CANCELLED.to_hresult() => Err(error.into()),
        _ => Ok(()),
    }
}

/// Opened by a person: installs or updates this copy, then shows how to pair a Mac.
pub fn open() -> Result<()> {
    let files = Files::new()?;
    if std::env::current_exe()? != files.program {
        let (title, text, action) = if install::is_installed() {
            (
                "Update Kafes Helper?",
                "The Macs that you allowed can connect again after the update.",
                w!("Update"),
            )
        } else {
            (
                "Set up this PC for Kafes?",
                "Kafes shows the apps of this PC on your Mac, from anywhere.\n\n\
                 Kafes Helper turns on Remote Desktop, lets it start single apps, and keeps a \
                 private tunnel open that starts with Windows. Only the Macs that you allow can \
                 use it. The Windows firewall stays as it is.",
                w!("Set up"),
            )
        };
        let answer = Dialog::Main.show(
            title,
            text,
            TD_SHIELD_ICON,
            &[button(PROCEED, action), CANCEL],
        )?;
        if answer != PROCEED {
            return Ok(());
        }
        install::install()?;
    }
    pair(&files)
}

pub fn uninstall() -> Result<()> {
    let answer = Dialog::Main.show(
        "Remove Kafes Helper?",
        "Your Macs can no longer reach this PC through Tailcat, and you have to pair them \
         again if you install Kafes Helper later. Remote Desktop stays on.",
        TD_WARNING_ICON,
        &[button(PROCEED, w!("Remove")), CANCEL],
    )?;
    if answer == PROCEED {
        install::uninstall()?;
        Dialog::Main.show("Kafes Helper was removed", "", TD_INFORMATION_ICON, &[OK])?;
    }
    Ok(())
}

pub fn failed(reason: &str) {
    let _ = Dialog::Main.show(
        "Kafes Helper cannot continue",
        reason,
        TD_WARNING_ICON,
        &[OK],
    );
}

/// Shows the pairing code, and asks about each Mac that tries to connect.
fn pair(files: &Files) -> Result<()> {
    let shown = RefCell::new((String::new(), String::new()));
    let declined = RefCell::new(Vec::<MacKey>::new());
    let copied = Cell::new(false);
    // The dialog keeps running while a question is open over it.
    let asking = Cell::new(false);
    let update = |window: HWND| {
        let address = fs::read_to_string(&files.address).unwrap_or_default();
        let ready = !address.is_empty();
        let allowed = files.allowed().unwrap_or_default().len();
        let status = status(files, ready, allowed, copied.get());
        if *shown.borrow() != status {
            set_text(window, TDE_MAIN_INSTRUCTION, &status.0);
            set_text(window, TDE_CONTENT, &status.1);
            enable(window, COPY, ready);
            enable(window, FORGET, allowed > 0);
            *shown.borrow_mut() = status;
        }
    };
    let ask =
        |window: HWND| -> Result<()> {
            let waiting = tunnel::keys(&fs::read_to_string(&files.waiting).unwrap_or_default());
            let allowed = files.allowed()?;
            let new = waiting
                .into_iter()
                .find(|key| !allowed.contains(key) && !declined.borrow().contains(key));
            let Some(key) = new else { return Ok(()) };
            // SAFETY: The window is of this process.
            let _ = unsafe { SetForegroundWindow(window) };
            let buttons = [
                button(SIGN_OUT, w!("Allow and sign out")),
                button(PROCEED, w!("Allow")),
                CANCEL,
            ];
            let answer = Dialog::Approval(window).show(
            "Allow this Mac?",
            &format!(
                "A Mac with your pairing code wants to connect:\n\n{}\n\nAllow it only if Kafes \
                 shows the same number on your Mac.\n\nWindows may not open apps on your Mac \
                 while you are signed in here. Save your work before you sign out.",
                key.number()
            ),
            TD_SHIELD_ICON,
            if own_session() { &buttons } else { &buttons[1..] },
        )?;
            if answer == PROCEED || answer == SIGN_OUT {
                files.allow(key)?;
                if answer == SIGN_OUT {
                    // Apps with unsaved work can still ask about it.
                    // SAFETY: The call has no other requirements.
                    unsafe { ExitWindowsEx(EWX_LOGOFF, SHTDN_REASON_FLAG_PLANNED) }?;
                }
            } else {
                declined.borrow_mut().push(key);
            }
            Ok(())
        };
    let events = |window: HWND, event: Event| {
        match event {
            Event::Created => update(window),
            Event::Tick => {
                update(window);
                if !asking.replace(true) {
                    if let Err(error) = ask(window) {
                        failed(&error.to_string());
                    }
                    asking.set(false);
                }
            }
            Event::Click(COPY) => {
                let address = fs::read_to_string(&files.address).unwrap_or_default();
                if address.is_empty() {
                    update(window);
                    return false;
                }
                match copy(window, &pairing_code(&address)) {
                    Ok(()) => copied.set(true),
                    Err(error) => failed(&error.to_string()),
                }
            }
            Event::Click(FORGET) => {
                if let Err(error) = files.change_allowed(Vec::clear) {
                    failed(&error.to_string());
                }
            }
            Event::Click(_) => return true,
        }
        false
    };
    let (title, text) = status(files, false, 0, false);
    Dialog::Pairing(&events).show(
        &title,
        &text,
        TD_INFORMATION_ICON,
        &[
            button(COPY, w!("Copy pairing code")),
            button(FORGET, w!("Remove all Macs")),
            button(IDCANCEL.0, w!("Close")),
        ],
    )?;
    Ok(())
}

fn status(files: &Files, ready: bool, allowed: usize, copied: bool) -> (String, String) {
    let problem = fs::read_to_string(&files.problem).unwrap_or_default();
    if !problem.is_empty() {
        return (
            "The tunnel does not open".to_owned(),
            format!(
                "Check the internet connection of this PC. Kafes Helper keeps trying.\n\n{problem}"
            ),
        );
    }
    if !ready {
        return (
            "Opening the tunnel…".to_owned(),
            "This takes a few seconds.".to_owned(),
        );
    }
    let mut text = "To add a Mac:\n\n\
                    1.  Copy the pairing code, and send it to your Mac.\n\
                    2.  In Kafes, choose Tailcat, paste the code and connect.\n\
                    3.  Come back to this window and allow the Mac."
        .to_owned();
    if copied {
        text += "\n\nThe pairing code is on the clipboard.";
    }
    let macs = match allowed {
        0 => return ("Pair your Mac".to_owned(), text),
        1 => "One Mac".to_owned(),
        count => format!("{count} Macs"),
    };
    text += "\n\nSign out of this PC before you use it from your Mac. You can close this window. \
             The tunnel stays open, also after a restart.";
    (format!("{macs} can connect to this PC"), text)
}

/// With the name of the PC, its user and their domain, for the fields of Kafes.
pub fn pairing_code(address: &str) -> String {
    let pc = std::env::var("COMPUTERNAME").unwrap_or_default();
    // This process may run as another administrator. Windows notes who signed in.
    let mut session = 0;
    // SAFETY: The process exists.
    let _ = unsafe { ProcessIdToSessionId(GetCurrentProcessId(), &mut session) };
    let name = LOCAL_MACHINE
        .open(format!(
            r"SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\LogonUI\SessionData\{session}"
        ))
        .and_then(|key| key.get_string("LoggedOnUser"))
        .or_else(|_| std::env::var("USERNAME"))
        .unwrap_or_default();
    let (user, domain) = tunnel::account(&name, &pc);
    // Kafes asks Tailcat for the port in the name of the PC.
    match service::remote_desktop_port() {
        3389 => tunnel::pairing_code(address, &pc, &user, &domain),
        port => tunnel::pairing_code(address, &format!("{pc}:{port}"), &user, &domain),
    }
}

/// Whether the person who signed in runs this. Windows signs nobody else out, such as the user
/// of a PC where an administrator only gave a password.
fn own_session() -> bool {
    let mut name = PWSTR::null();
    let mut length = 0;
    // SAFETY: Windows allocates the name, which ends with a null.
    unsafe {
        let found = WTSQuerySessionInformationW(
            None,
            WTS_CURRENT_SESSION,
            WTSUserName,
            &mut name,
            &mut length,
        );
        if found.is_err() {
            return false;
        }
        let user = name.to_string().unwrap_or_default();
        WTSFreeMemory(name.0.cast());
        std::env::var("USERNAME").is_ok_and(|own| own.eq_ignore_ascii_case(&user))
    }
}

fn copy(window: HWND, text: &str) -> Result<()> {
    let text: Vec<u16> = text.encode_utf16().chain([0]).collect();
    // SAFETY: The memory has the size of the text. Windows owns it once it is on the clipboard.
    unsafe {
        let memory = Owned::new(GlobalAlloc(GMEM_MOVEABLE, size_of_val(&text[..]))?);
        let target = GlobalLock(*memory);
        if target.is_null() {
            return Err(Error::from_thread().into());
        }
        std::ptr::copy_nonoverlapping(text.as_ptr(), target.cast(), text.len());
        let _ = GlobalUnlock(*memory);
        let mark = Owned::new(GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, 4)?);
        // The address is a secret. Keep it out of the clipboard history and the cloud, which
        // Windows does once this format has any data.
        let private = RegisterClipboardFormatW(w!("ExcludeClipboardContentFromMonitorProcessing"));
        if private == 0 {
            return Err(Error::from_thread().into());
        }
        OpenClipboard(Some(window))?;
        let result = EmptyClipboard().and_then(|()| {
            SetClipboardData(private, Some(HANDLE(mark.0)))?;
            std::mem::forget(mark);
            SetClipboardData(u32::from(CF_UNICODETEXT.0), Some(HANDLE(memory.0)))?;
            std::mem::forget(memory);
            Ok(())
        });
        let _ = CloseClipboard();
        result?;
    }
    Ok(())
}

fn set_text(window: HWND, element: TASKDIALOG_ELEMENTS, text: &str) {
    let text = HSTRING::from(text);
    // SAFETY: The dialog copies the text before the call returns.
    unsafe {
        SendMessageW(
            window,
            TDM_SET_ELEMENT_TEXT.0 as u32,
            Some(WPARAM(element.0 as usize)),
            Some(LPARAM(text.as_ptr() as isize)),
        )
    };
}

fn enable(window: HWND, button: i32, enabled: bool) {
    // SAFETY: The message carries no pointers.
    unsafe {
        SendMessageW(
            window,
            TDM_ENABLE_BUTTON.0 as u32,
            Some(WPARAM(button as usize)),
            Some(LPARAM(isize::from(enabled))),
        )
    };
}

enum Event {
    Created,
    /// Five times a second.
    Tick,
    Click(i32),
}

/// Returns whether a click closes the dialog.
type Events<'a> = &'a dyn Fn(HWND, Event) -> bool;

const fn button(id: i32, label: PCWSTR) -> TASKDIALOG_BUTTON {
    TASKDIALOG_BUTTON {
        nButtonID: id,
        pszButtonText: label,
    }
}

const OK: TASKDIALOG_BUTTON = button(IDCANCEL.0, w!("OK"));
const CANCEL: TASKDIALOG_BUTTON = button(IDCANCEL.0, w!("Cancel"));

enum Dialog<'a> {
    Main,
    Pairing(Events<'a>),
    Approval(HWND),
}

impl Dialog<'_> {
    /// Returns the button that closed the dialog.
    fn show(
        &self,
        title: &str,
        text: &str,
        icon: PCWSTR,
        buttons: &[TASKDIALOG_BUTTON],
    ) -> Result<i32> {
        let window_title = HSTRING::from(NAME);
        let title = HSTRING::from(title);
        let text = HSTRING::from(text);
        let mut config = TASKDIALOGCONFIG {
            cbSize: size_of::<TASKDIALOGCONFIG>() as u32,
            pszWindowTitle: PCWSTR(window_title.as_ptr()),
            Anonymous1: TASKDIALOGCONFIG_0 { pszMainIcon: icon },
            pszMainInstruction: PCWSTR(title.as_ptr()),
            pszContent: PCWSTR(text.as_ptr()),
            cButtons: buttons.len() as u32,
            pButtons: buttons.as_ptr(),
            ..Default::default()
        };
        let flags = TDF_ALLOW_DIALOG_CANCELLATION | TDF_SIZE_TO_CONTENT;
        config.dwFlags = match self {
            Self::Main => flags | TDF_CAN_BE_MINIMIZED,
            Self::Pairing(events) => {
                config.pfCallback = Some(callback);
                config.lpCallbackData = std::ptr::from_ref(events) as isize;
                flags | TDF_CAN_BE_MINIMIZED | TDF_CALLBACK_TIMER
            }
            Self::Approval(parent) => {
                config.hwndParent = *parent;
                config.nDefaultButton = IDCANCEL.0; // Enter must never approve a Mac.
                flags
            }
        };
        let mut clicked = 0;
        // SAFETY: Everything that the configuration points to outlives the call.
        unsafe { TaskDialogIndirect(&config, Some(&mut clicked), None, None) }?;
        Ok(clicked)
    }
}

unsafe extern "system" fn callback(
    window: HWND,
    notification: TASKDIALOG_NOTIFICATIONS,
    value: WPARAM,
    _more: LPARAM,
    data: isize,
) -> HRESULT {
    // SAFETY: `show` passes its events, which live until the dialog closes.
    let events = unsafe { &*(data as *const Events<'_>) };
    let closes = match notification {
        TDN_CREATED => events(window, Event::Created),
        TDN_TIMER => events(window, Event::Tick),
        TDN_BUTTON_CLICKED => events(window, Event::Click(value.0 as i32)),
        _ => true,
    };
    if notification == TDN_BUTTON_CLICKED && !closes {
        S_FALSE
    } else {
        S_OK
    }
}
