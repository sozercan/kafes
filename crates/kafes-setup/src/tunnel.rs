//! What Kafes Setup and Tailcat tell each other, and the code that pairs a Mac.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde::{Deserialize, Serialize};

const KEY: &str = "nodekey:";

/// The public key of a Mac, in the form that Tailcat reads and writes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MacKey(String);

impl MacKey {
    pub fn parse(text: &str) -> Option<Self> {
        let digits = text.strip_prefix(KEY)?;
        let valid = digits.len() == 64
            && digits
                .bytes()
                .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'));
        valid.then(|| Self(text.to_owned()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    /// The part that people compare. Kafes shows the same.
    pub fn number(&self) -> String {
        let digits = &self.0[KEY.len()..];
        [0, 4, 8, 12]
            .map(|start| &digits[start..start + 4])
            .join(" ")
    }
}

/// Reads a list of keys, one per line. Anything else in it is of no use.
pub fn keys(text: &str) -> Vec<MacKey> {
    let mut keys = Vec::new();
    for key in text.lines().filter_map(|line| MacKey::parse(line.trim())) {
        if !keys.contains(&key) {
            keys.push(key);
        }
    }
    keys
}

pub fn list(keys: &[MacKey]) -> String {
    keys.iter()
        .map(|key| format!("{}\n", key.as_str()))
        .collect()
}

/// The value of `--allow`. An empty one would allow everybody.
pub fn allowance(keys: &[MacKey]) -> String {
    if keys.is_empty() {
        return "none".to_owned();
    }
    let keys: Vec<&str> = keys.iter().map(MacKey::as_str).collect();
    keys.join(",")
}

/// The Mac that a line of Tailcat's log says it turned away.
pub fn refused(line: &str) -> Option<MacKey> {
    let (_, rest) = line.split_once("ignoring meow from ")?;
    MacKey::parse(rest.strip_suffix(": not in allowedClients")?)
}

/// The address in the first line that `tailcat --json serve` writes.
pub fn address(line: &str) -> Option<String> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Listening {
        listen_addr: String,
    }
    let address = serde_json::from_str::<Listening>(line).ok()?.listen_addr;
    let valid = address.starts_with("tc")
        && address.len() <= 4096
        && address
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'));
    valid.then_some(address)
}

/// Takes apart what Windows calls the signed-in user, for the fields of Kafes.
pub fn account(name: &str, pc: &str) -> (String, String) {
    let (domain, user) = name.split_once('\\').unwrap_or(("", name));
    let (domain, user) = match domain.to_lowercase() {
        // A work account signs in with an address that Windows does not say here.
        cloud if cloud == "azuread" => ("", ""),
        // The address of a Microsoft account is enough.
        local if local == "microsoftaccount" || local == "." => ("", user),
        local if local == pc.to_lowercase() => ("", user),
        // Windows itself, as in a script that a management tool runs.
        _ if user.ends_with('$') => ("", ""),
        _ => (domain, user),
    };
    (user.to_owned(), domain.to_owned())
}

/// What Kafes needs to know of this PC. Knowing it is not enough to connect.
pub fn pairing_code(address: &str, pc: &str, user: &str, domain: &str) -> String {
    #[derive(Serialize)]
    struct Pc<'a> {
        pc: &'a str,
        user: &'a str,
        domain: &'a str,
    }
    let details = serde_json::to_vec(&Pc { pc, user, domain }).expect("strings always serialize");
    format!("{address}#{}", STANDARD.encode(details))
}

#[cfg(test)]
mod tests {
    use super::*;

    const DIGITS: &str = "884db9bb1b0374951b46e1a8ccb615e6c8994588dd7e50feea133789b2cba807";

    fn key() -> MacKey {
        MacKey::parse(&format!("nodekey:{DIGITS}")).unwrap()
    }

    // The lines are from Tailcat 0.6.0.
    #[test]
    fn reads_what_tailcat_writes() {
        let line = format!(
            "2026/12/23 14:43:04 ignoring meow from nodekey:{DIGITS}: not in allowedClients"
        );
        assert_eq!(refused(&line), Some(key()));
        assert_eq!(refused(&line.replace("not in", "in")), None);
        assert_eq!(
            refused("ignoring meow from nodekey:12: not in allowedClients"),
            None
        );
        assert_eq!(
            address(r#"{"listenAddr":"tcomFw-WCC_j"}"#).as_deref(),
            Some("tcomFw-WCC_j")
        );
        assert_eq!(address(r#"{"listenAddr":"tc a"}"#), None);
        assert_eq!(address("# Selected bootstrap relay region 302"), None);
    }

    #[test]
    fn nobody_is_allowed_until_somebody_is() {
        assert_eq!(allowance(&[]), "none");
        assert_eq!(allowance(&keys("\nnodekey:short\n")), "none");
        let other = MacKey::parse(&format!("nodekey:{}", "a".repeat(64))).unwrap();
        let both = [key(), other];
        assert_eq!(keys(&(list(&both) + &list(&both))), both);
        assert_eq!(allowance(&both).split(',').count(), 2);
    }

    #[test]
    fn a_key_is_never_part_of_an_option() {
        for text in ["nodekey:", "none", &format!("nodekey:{DIGITS},none")] {
            assert_eq!(MacKey::parse(text), None);
        }
        assert_eq!(
            MacKey::parse(&format!("nodekey:{}", DIGITS.to_uppercase())),
            None
        );
        assert_eq!(key().number(), "884d b9bb 1b03 7495");
    }

    #[test]
    fn a_pairing_code_names_the_pc_and_the_user() {
        let code = pairing_code("tcabc", "DESK-42", "Zoë", "CORP");
        let (address, details) = code.split_once('#').unwrap();
        assert_eq!(address, "tcabc");
        let details: serde_json::Value =
            serde_json::from_slice(&STANDARD.decode(details).unwrap()).unwrap();
        assert_eq!(
            details,
            serde_json::json!({"pc": "DESK-42", "user": "Zoë", "domain": "CORP"})
        );
    }

    #[test]
    fn an_account_fills_only_what_kafes_needs() {
        for (name, user, domain) in [
            (r"DESK-42\me", "me", ""),
            (r".\me", "me", ""),
            ("me", "me", ""),
            (r"MicrosoftAccount\me@example.com", "me@example.com", ""),
            (r"AzureAD\MeMyself", "", ""),
            (r"CORP\me", "me", "CORP"),
            ("DESK-42$", "", ""),
            (r"CORP\DESK-42$", "", ""),
        ] {
            assert_eq!(
                account(name, "Desk-42"),
                (user.to_owned(), domain.to_owned())
            );
        }
    }
}
