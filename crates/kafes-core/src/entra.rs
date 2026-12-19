//! The browser gets an authorization URL. Only the native core holds the PKCE
//! verifier, proof-of-possession key and short-lived RDP access token.

use std::ffi::CString;
use std::sync::Arc;

use anyhow::{Context as _, ensure};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use ironrdp_client::config::Destination;
use ironrdp_client::entra::{EntraAuthSession, EntraAuthorization, EntraPeer, RdpResource};
use serde::Deserialize;
use url::Url;
use uuid::Uuid;

use crate::session::Settings;

const CLIENT_ID: Uuid = uuid::uuid!("63896e48-3d27-4ce2-9968-610b4af62c5d");
const REDIRECT: &str = "dev.kafes.kafes://auth";

/// The public enrollment data exported by windows/entra.ps1.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Enrollment {
    pc: String,
    client: Option<String>,
    tenant: String,
    device: String,
    issuer: String,
}

#[derive(Clone)]
pub struct Authorization {
    pub(crate) profile_id: CString,
    host: String,
    username: String,
    auth: Arc<EntraAuthSession>,
}

impl Authorization {
    pub(crate) fn for_session(&self, settings: &Settings) -> anyhow::Result<Arc<EntraAuthSession>> {
        ensure!(
            settings.tailcat.is_some()
                && !settings.insecure
                && settings.password.is_empty()
                && settings.domain.is_none()
                && self.host == settings.host
                && self.username == settings.username,
            "Entra sign-in requires the original PC and account over Tailcat without a password"
        );
        ensure!(!self.auth.is_expired(), "Sign in to Microsoft Entra again.");
        Ok(self.auth.clone())
    }
}

pub(crate) struct SignIn {
    pub url: CString,
    host: String,
    username: String,
    pending: Option<EntraAuthorization>,
    pub ready: Option<Authorization>,
}

fn runtime() -> anyhow::Result<tokio::runtime::Runtime> {
    Ok(tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?)
}

impl SignIn {
    pub fn begin(host: String, username: String, setup: &str) -> anyhow::Result<Self> {
        ensure!(setup.len() <= 32768, "The Entra setup is too long.");
        let enrollment: Enrollment = STANDARD
            .decode(setup)
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .context("Paste the Entra setup from windows/entra.ps1.")?;
        let destination = Destination::new(&host)?;
        let name = destination.name();
        ensure!(
            (1..=63).contains(&name.len())
                && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
                && name.bytes().any(|b| b.is_ascii_alphabetic())
                && !name.starts_with('-')
                && !name.ends_with('-')
                && destination.port() != 0
                && name.eq_ignore_ascii_case(&enrollment.pc),
            "Use the exact Windows PC name from Entra setup, optionally followed by a port."
        );
        ensure!(
            username
                .split_once('@')
                .is_some_and(|(user, domain)| !user.is_empty()
                    && !domain.is_empty()
                    && !domain.contains('@'))
                && !username
                    .chars()
                    .any(|c| c.is_whitespace() || c.is_control()),
            "Enter your work email address for Microsoft Entra."
        );
        // Older exports used a nil UUID when no client was specified.
        let client = enrollment
            .client
            .as_deref()
            .map(Uuid::parse_str)
            .transpose()
            .context("Invalid Entra client ID.")?
            .filter(|id| !id.is_nil())
            .unwrap_or(CLIENT_ID);
        let issuer = STANDARD
            .decode(enrollment.issuer)
            .context("Invalid Entra issuer.")?;
        let peer = EntraPeer::new(&enrollment.tenant, &enrollment.device, &issuer)?;
        let request = runtime()?
            .block_on(EntraAuthorization::begin(
                &client.to_string(),
                Url::parse(REDIRECT)?,
                RdpResource::HostName(name.to_owned()),
            ))?
            .with_peer_account(peer, &username);

        // ASWebAuthenticationSession returns a callback URL, not a form POST.
        let mut url = request.authorization_url().clone();
        let pairs = request
            .authorization_url()
            .query_pairs()
            .filter(|(key, _)| key != "response_mode");
        url.query_pairs_mut()
            .clear()
            .extend_pairs(pairs)
            .append_pair("response_mode", "query");
        Ok(Self {
            url: CString::new(url.as_str())?,
            host,
            username,
            pending: Some(request),
            ready: None,
        })
    }

    pub fn complete(&mut self, callback: &str) -> anyhow::Result<()> {
        let request = self
            .pending
            .take()
            .context("This sign-in has already ended.")?;
        let code = authorization_code(callback, request.state())?;
        let state = request.state().to_owned();
        let auth = runtime()?.block_on(request.complete(&code, &state))
            .context("Microsoft Entra could not authorize RDP. Use the same work account and check the Kafes app permissions.")?;
        let profile_id = auth
            .profile_id()
            .context("Missing Microsoft Entra account identity.")?;
        self.ready = Some(Authorization {
            profile_id: CString::new(profile_id)?,
            host: self.host.clone(),
            username: self.username.clone(),
            auth: Arc::new(auth),
        });
        Ok(())
    }
}

/// Never echo the callback, authorization code, or provider error text to the UI or logs.
fn authorization_code(callback: &str, expected_state: &str) -> anyhow::Result<String> {
    let mut url = Url::parse(callback).context("Invalid Microsoft sign-in response.")?;
    let mut state = None;
    let mut code = None;
    let mut rejected = false;
    for (name, value) in url.query_pairs() {
        match name.as_ref() {
            "state" if state.is_none() => state = Some(value.into_owned()),
            "code" if code.is_none() => code = Some(value.into_owned()),
            "state" | "code" | "error" => rejected = true,
            _ => {}
        }
    }
    url.set_query(None);
    ensure!(
        url.as_str() == REDIRECT && state.as_deref() == Some(expected_state),
        "Microsoft returned a response for a different sign-in."
    );
    ensure!(
        !rejected,
        "Microsoft did not authorize this sign-in. Check your account and the Kafes RDP permission."
    );
    code.filter(|s| !s.is_empty())
        .context("Microsoft did not return a sign-in code.")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn system_sign_in_binds_the_pc_name_and_tenant_without_a_port_or_tunnel_secrets() {
        let issuer = rcgen::generate_simple_self_signed(vec!["issuer.example".into()]).unwrap();
        let tenant = "aed129f9-70d1-43d4-ac8a-83ad6196c584";
        let setup = STANDARD.encode(
            serde_json::json!({
                "pc": "DESK-42",
                "device": "1d9df62c-8ef8-4c7a-9d87-351776ab4186",
                "tenant": tenant,
                "issuer": STANDARD.encode(issuer.cert.der()),
            })
            .to_string(),
        );
        for pc in ["other", "desk-42.localhost", "127.0.0.1", "desk-42:0"] {
            assert!(SignIn::begin(pc.into(), "user@example.com".into(), &setup).is_err());
        }
        let mut flow =
            SignIn::begin("desk-42:3392".into(), "user+tag@example.com".into(), &setup).unwrap();
        let url = Url::parse(flow.url.to_str().unwrap()).unwrap();
        assert_eq!(url.host_str(), Some("login.microsoftonline.com"));
        assert_eq!(url.path(), format!("/{tenant}/oauth2/v2.0/authorize"));
        let pairs: std::collections::HashMap<_, _> = url.query_pairs().into_owned().collect();
        assert_eq!(pairs["client_id"], CLIENT_ID.to_string());
        assert_eq!(
            pairs["scope"],
            "ms-device-service://termsrv.wvd.microsoft.com/name/desk-42/user_impersonation openid profile"
        );
        assert_eq!(pairs["response_mode"], "query");
        assert_eq!(pairs["redirect_uri"], REDIRECT);
        assert_eq!(pairs["login_hint"], "user+tag@example.com");
        assert_ne!(pairs["nonce"], pairs["state"]);
        assert_eq!(pairs["code_challenge_method"], "S256");
        assert!(!pairs.contains_key("code_verifier"));
        assert!(
            flow.complete("dev.kafes.kafes://auth?state=wrong&code=unused")
                .is_err()
        );
        assert!(flow.ready.is_none());
        assert!(
            flow.complete(&format!("{REDIRECT}?state={}&code=unused", pairs["state"]))
                .is_err()
        );
    }

    #[test]
    fn callbacks_require_one_code_and_matching_state_on_the_exact_redirect() {
        assert_eq!(
            authorization_code("dev.kafes.kafes://auth?code=a%2Bb&state=one", "one").unwrap(),
            "a+b"
        );
        for callback in [
            "other://auth?code=x&state=one",
            "dev.kafes.kafes://other?code=x&state=one",
            "dev.kafes.kafes://auth/extra?code=x&state=one",
            "dev.kafes.kafes://auth?code=x&state=one#another",
            "dev.kafes.kafes://auth?code=x&state=one&code=y",
            "dev.kafes.kafes://auth?code=x&state=one&state=two",
            "dev.kafes.kafes://auth?code=x&state=one&error=denied",
            "dev.kafes.kafes://auth?code=x",
            "dev.kafes.kafes://auth?code=&state=one",
        ] {
            assert!(authorization_code(callback, "one").is_err());
        }
    }

    #[test]
    fn an_authorized_session_cannot_be_retargeted_or_downgraded() {
        use crate::keymap::CommandKey;
        use crate::session::ClipboardMode;
        use crate::tailcat::Tunnel;
        use crate::trust::ServerTrust;
        use crate::windows::Rect;
        use ironrdp_client::entra::EntraPopKey;
        use std::time::Duration;

        let auth = EntraAuthSession::from_pop_token(
            "synthetic".into(),
            Duration::from_secs(60),
            EntraPopKey::generate().unwrap(),
            RdpResource::HostName("pc".into()).uri().unwrap(),
            None,
        )
        .unwrap();
        let authorization = Authorization {
            profile_id: CString::new("synthetic").unwrap(),
            host: "pc".into(),
            username: "user@example.com".into(),
            auth: Arc::new(auth),
        };
        let mut settings = Settings {
            host: authorization.host.clone(),
            entra: Some(authorization.clone()),
            username: authorization.username.clone(),
            password: String::new(),
            domain: None,
            tailcat: Some(Tunnel {
                helper: "/unused".into(),
                input: "unused".into(),
            }),
            desktop_width: 1600,
            desktop_height: 900,
            scale_percent: 100,
            work_area: Rect {
                x: 0,
                y: 0,
                width: 1600,
                height: 900,
            },
            command_key: CommandKey::Control,
            clipboard: ClipboardMode::Off,
            audio: false,
            video: false,
            keyboard_layout: 0x0409,
            insecure: false,
            server_trust: ServerTrust::FirstUse,
        };
        let trust = crate::trust::TrustGuard::new(ServerTrust::FirstUse);
        let config = crate::session::build_config(&settings, &trust).unwrap();
        assert!(config.connector().enable_tls);
        assert!(!config.connector().enable_credssp);
        assert!(config.certificate_validation_callback().is_none());
        settings.insecure = true;
        assert!(crate::session::build_config(&settings, &trust).is_err());
        settings.insecure = false;
        settings.password = "unused".into();
        assert!(crate::session::build_config(&settings, &trust).is_err());
        settings.password.clear();
        settings.host = "another".into();
        assert!(crate::session::build_config(&settings, &trust).is_err());
        settings.host = authorization.host.clone();
        settings.tailcat = None;
        assert!(crate::session::build_config(&settings, &trust).is_err());
    }
}
