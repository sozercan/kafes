//! The notifications that Windows keeps for the user, from every app.

use std::collections::HashSet;

use kafes_helper::protocol::{Message, Notification};
use windows::UI::Notifications::Management::{
    UserNotificationListener, UserNotificationListenerAccessStatus,
};
use windows::UI::Notifications::{KnownNotificationBindings, NotificationKinds, UserNotification};
use windows::core::Result;

pub struct Notifications {
    listener: UserNotificationListener,
    /// The ones there at the last look. `None` until the first, as Kafes only tells of new ones.
    known: Option<HashSet<u32>>,
    /// The ones that Kafes can still show from before the first look, or before the user took
    /// the permission away.
    shown: HashSet<u32>,
}

impl Notifications {
    pub fn new(shown: HashSet<u32>) -> Result<Self> {
        let listener = UserNotificationListener::Current()?;
        if listener.GetAccessStatus()? == UserNotificationListenerAccessStatus::Unspecified {
            // Windows may refuse to ask. The user can still allow it in Settings.
            let _ = listener
                .RequestAccessAsync()
                .and_then(|answer| answer.join());
        }
        Ok(Self {
            listener,
            known: None,
            shown,
        })
    }

    /// What is new or gone since the last call, or `None` without permission to look.
    pub fn changes(&mut self) -> Option<Vec<Message>> {
        // Without permission, the list would just be empty.
        if self.listener.GetAccessStatus() != Ok(UserNotificationListenerAccessStatus::Allowed) {
            if let Some(known) = self.known.take() {
                self.shown = known;
            }
            return None;
        }
        let Ok(list) = self
            .listener
            .GetNotificationsAsync(NotificationKinds::Toast)
            .and_then(|list| list.join())
        else {
            // The next look may work again.
            return Some(Vec::new());
        };
        let current: Vec<(u32, UserNotification)> = list
            .into_iter()
            .filter_map(|notification| Some((notification.Id().ok()?, notification)))
            .collect();
        let ids = current.iter().map(|(id, _)| *id).collect();
        let last = self.known.replace(ids);
        let is_first = last.is_none();
        let known = last.unwrap_or_else(|| std::mem::take(&mut self.shown));
        let mut changes: Vec<Message> = known
            .iter()
            .filter(|id| current.iter().all(|(current, _)| current != *id))
            .map(|id| Message::Removed(*id))
            .collect();
        if is_first {
            return Some(changes);
        }
        changes.extend(
            current
                .iter()
                .filter(|(id, _)| !known.contains(id))
                .filter_map(|(id, notification)| describe(*id, notification).ok())
                .map(Message::Posted),
        );
        Some(changes)
    }
}

fn describe(id: u32, notification: &UserNotification) -> Result<Notification> {
    let visual = notification.Notification()?.Visual()?;
    // Older apps use other templates.
    let binding = visual
        .GetBinding(&KnownNotificationBindings::ToastGeneric()?)
        .or_else(|_| visual.Bindings()?.GetAt(0))?;
    let mut lines = binding
        .GetTextElements()?
        .into_iter()
        .filter_map(|element| Some(element.Text().ok()?.to_string()))
        .filter(|text| !text.trim().is_empty());
    let title = lines.next().unwrap_or_default();
    let body = lines.collect::<Vec<_>>().join("\n");
    // Windows does not know every app that sends one.
    let app = notification.AppInfo().ok();
    Ok(Notification {
        id,
        app_name: app
            .as_ref()
            .and_then(|app| app.DisplayInfo().ok()?.DisplayName().ok())
            .unwrap_or_default()
            .to_string(),
        app_id: app
            .and_then(|app| app.AppUserModelId().ok())
            .unwrap_or_default()
            .to_string(),
        title,
        body,
    })
}
