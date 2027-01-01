//! The user's sessions on the PC. Windows keeps one for the apps and one for the desktop.

use std::thread::sleep;
use std::time::Duration;

use windows::UI::Notifications::ToastNotificationManager;
use windows::Win32::System::RemoteDesktop::{
    ProcessIdToSessionId, WTS_INFO_CLASS, WTS_SESSION_INFOW, WTSDomainName, WTSEnumerateSessionsW,
    WTSFreeMemory, WTSLogoffSession, WTSQuerySessionInformationW, WTSUserName,
};
use windows::Win32::System::Threading::GetCurrentProcessId;
use windows::core::{HRESULT, HSTRING, PWSTR};

use crate::Result;

/// Windows passes notifications only to the session that the user signed in to first.
const WPN_E_PLATFORM_UNAVAILABLE: HRESULT = HRESULT(0x803E_0105_u32 as i32);

/// "OK", then "quiet" if this session gets no notifications, then the numbers of the others.
pub fn list() -> Result<Vec<u8>> {
    answer(&others()?)
}

/// Signs out only of those of `ids` that are still there, and answers with the rest.
pub fn sign_out(ids: &[&str]) -> Result<Vec<u8>> {
    let ids: Vec<u32> = ids.iter().map(|id| id.parse()).collect::<Result<_, _>>()?;
    let (gone, rest): (Vec<_>, Vec<_>) = others()?.into_iter().partition(|id| ids.contains(id));
    for id in gone {
        // SAFETY: The call has no other requirements.
        unsafe { WTSLogoffSession(None, id, true) }?;
    }
    answer(&rest)
}

/// Windows ends this program as well.
pub fn sign_out_here() -> Result<Vec<u8>> {
    // SAFETY: The call has no other requirements.
    unsafe { WTSLogoffSession(None, own()?, false) }?;
    Ok(b"OK".to_vec())
}

fn answer(others: &[u32]) -> Result<Vec<u8>> {
    let mut words = vec!["OK".to_owned()];
    if !gets_notifications() {
        words.push("quiet".to_owned());
    }
    words.extend(others.iter().map(u32::to_string));
    Ok(words.join(" ").into_bytes())
}

fn gets_notifications() -> bool {
    let sender = HSTRING::from("Microsoft.Windows.Explorer");
    // A new session may need a moment.
    for attempt in 0..5 {
        match ToastNotificationManager::CreateToastNotifierWithId(&sender) {
            Err(error) if error.code() == WPN_E_PLATFORM_UNAVAILABLE => {}
            _ => return true,
        }
        if attempt < 4 {
            sleep(Duration::from_secs(1));
        }
    }
    false
}

fn own() -> Result<u32> {
    let mut session = 0;
    // SAFETY: The process exists.
    unsafe { ProcessIdToSessionId(GetCurrentProcessId(), &mut session) }?;
    Ok(session)
}

/// The sessions of the same user, without this one.
fn others() -> Result<Vec<u32>> {
    let own = own()?;
    let user = user(own).ok_or("Windows does not say who signed in.")?;
    let mut list: *mut WTS_SESSION_INFOW = std::ptr::null_mut();
    let mut count = 0;
    // SAFETY: Windows allocates the list, which is copied and then freed once.
    let ids: Vec<u32> = unsafe {
        WTSEnumerateSessionsW(None, 0, 1, &mut list, &mut count)?;
        let ids = std::slice::from_raw_parts(list, count as usize)
            .iter()
            .map(|session| session.SessionId)
            .collect();
        WTSFreeMemory(list.cast());
        ids
    };
    Ok(ids
        .into_iter()
        .filter(|id| *id != own && self::user(*id).as_ref() == Some(&user))
        .collect())
}

/// Windows does not tell about the sessions of other people, and some have no user.
fn user(session: u32) -> Option<String> {
    let name = text(session, WTSUserName).filter(|name| !name.is_empty())?;
    Some(format!("{}\\{name}", text(session, WTSDomainName)?).to_lowercase())
}

fn text(session: u32, kind: WTS_INFO_CLASS) -> Option<String> {
    let mut text = PWSTR::null();
    let mut length = 0;
    // SAFETY: Windows allocates the text, which ends with a null and is freed once.
    unsafe {
        WTSQuerySessionInformationW(None, session, kind, &mut text, &mut length).ok()?;
        let copy = text.to_string();
        WTSFreeMemory(text.0.cast());
        copy.ok()
    }
}
