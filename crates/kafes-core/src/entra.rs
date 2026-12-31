//! The browser gets an authorization URL. Only the native core holds the PKCE
//! verifier, proof-of-possession key and short-lived RDP access token.

mod cache;

pub(crate) use cache::forget_status;

use std::ffi::CString;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context as _, ensure};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use ironrdp::core::{ReadCursor, decode, encode_vec};
use ironrdp::pdu::nego::{ConnectionConfirm, ConnectionRequest, RequestFlags, SecurityProtocol};
use ironrdp::pdu::tpkt::TpktHeader;
use ironrdp::pdu::x224::X224;
use ironrdp_client::config::Destination;
use ironrdp_client::entra::{EntraAuthSession, EntraAuthorization, EntraPeer, RdpResource};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWrite, AsyncWriteExt as _};
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::session::Settings;
use crate::tailcat::Tunnel;

pub(crate) const CLIENT_ID: Uuid = uuid::uuid!("63896e48-3d27-4ce2-9968-610b4af62c5d");
const NATIVE_REDIRECT: &str = "https://login.microsoftonline.com/common/oauth2/nativeclient";
const RDC_REDIRECT: &str = "msauth.com.microsoft.rdc.macos://auth";
const KAFES_REDIRECT: &str = "msauth.dev.kafes.Kafes://auth";

/// Only public data crosses back to preferences. A first visit via Tailcat
/// has a server key but no tenant or device ID until the TLS probe succeeds.
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Enrollment {
    pc: String,
    client: Option<String>,
    tenant: Option<String>,
    device: Option<String>,
    issuer: Option<String>,
    server_key: Option<String>,
    #[serde(skip_serializing)]
    previous_client: Option<String>,
    #[serde(skip_serializing)]
    previous_tenant: Option<String>,
    #[serde(skip_serializing)]
    previous_device: Option<String>,
}

impl Enrollment {
    fn bind_device(&mut self, peer: &EntraPeer) -> anyhow::Result<()> {
        let tenant = peer.tenant_id();
        let device = peer.device_id();
        match (&self.tenant, &self.device) {
            (None, None) => {
                // A pasted address is probed afresh. A saved registration
                // follows the verified device, never just its Windows name.
                if let (None, Some(t), Some(d)) =
                    (&self.client, &self.previous_tenant, &self.previous_device)
                    && Uuid::parse_str(t)? == tenant
                    && Uuid::parse_str(d)? == device
                {
                    self.client = self.previous_client.take();
                }
                self.tenant = Some(tenant.to_string());
                self.device = Some(device.to_string());
            }
            (Some(t), Some(d))
                if Uuid::parse_str(t)? == tenant && Uuid::parse_str(d)? == device => {}
            _ => anyhow::bail!(
                "The Entra tenant or Windows device changed. Verify the PC and paste its Tailcat address again."
            ),
        }
        Ok(())
    }
}

/// The trusted Tailcat endpoint must be on the Windows PC. Request only RDSAAD
/// and finish TLS to verify possession of the key. Never send an account name,
/// token or password on this connection. The real session checks this exact leaf.
async fn discover_peer(
    mut stream: impl AsyncRead + AsyncWrite + Unpin,
    name: &str,
) -> anyhow::Result<EntraPeer> {
    let request = X224(ConnectionRequest {
        nego_data: None,
        flags: RequestFlags::empty(),
        protocol: SecurityProtocol::RDSAAD,
        correlation_info: None,
    });
    const CLOSED: &str =
        "The connection closed before the PC answered. Check that Remote Desktop is turned on.";
    stream
        .write_all(&encode_vec(&request)?)
        .await
        .context(CLOSED)?;
    let mut packet = vec![0; TpktHeader::SIZE];
    stream.read_exact(&mut packet).await.context(CLOSED)?;
    let header = TpktHeader::read(&mut ReadCursor::new(&packet))?;
    packet.resize(usize::from(header.packet_length), 0);
    stream
        .read_exact(&mut packet[TpktHeader::SIZE..])
        .await
        .context(CLOSED)?;
    ensure!(
        matches!(
            decode::<X224<ConnectionConfirm>>(&packet)?.0,
            ConnectionConfirm::Response {
                protocol: SecurityProtocol::RDSAAD,
                ..
            }
        ),
        "The PC did not accept Microsoft Entra authentication for Remote Desktop."
    );
    let (mut tls, _) = ironrdp_tls::upgrade_with_certificate_validation_callback(
        stream,
        name,
        Arc::new(|der, _, _| EntraPeer::from_pinned_server(der).is_ok()),
    )
    .await
    .context("The PC did not present a valid Entra device certificate over Tailcat.")?;
    // Check the leaf even if the system trusted it and skipped the callback.
    let leaf = tls
        .get_ref()
        .1
        .peer_certificates()
        .and_then(|chain| chain.first())
        .context("Missing Entra device certificate.")?;
    let peer = EntraPeer::from_pinned_server(leaf).context("Invalid Entra device certificate.")?;
    // Give the helper time to forward close_notify before its process is
    // reaped. Windows may already have sent a challenge, which we discard.
    let _ = tokio::time::timeout(Duration::from_secs(1), async {
        tls.shutdown().await?;
        tokio::io::copy(&mut tls, &mut tokio::io::sink()).await
    })
    .await;
    Ok(peer)
}

#[derive(Clone)]
struct Target {
    host: String,
    username: String,
    tunnel: Tunnel,
}

#[derive(Clone)]
pub struct Authorization {
    pub(crate) profile_id: CString,
    target: Target,
    auth: Arc<EntraAuthSession>,
}

impl Authorization {
    pub(crate) fn is_current(&self) -> bool {
        !self.auth.is_expired()
    }

    pub(crate) fn for_session(&self, settings: &Settings) -> anyhow::Result<Arc<EntraAuthSession>> {
        ensure!(
            settings
                .tailcat
                .as_ref()
                .is_some_and(|tunnel| tunnel.is_same_peer(&self.target.tunnel))
                && !settings.insecure
                && settings.password.is_empty()
                && settings.domain.is_none()
                && self.target.host == settings.host
                && self.target.username == settings.username,
            "Entra sign-in requires the original PC and account over Tailcat without a password"
        );
        ensure!(self.is_current(), "Sign in to Microsoft Entra again.");
        Ok(self.auth.clone())
    }
}

pub(crate) struct SignIn {
    // Both strings are borrowed by C until the handle is freed, even after completion.
    pub url: CString,
    pub setup: CString,
    redirect: String,
    broker: bool,
    cache: Option<cache::Cache>,
    phase: Phase,
}

enum Phase {
    Pending(Box<EntraAuthorization>, Target),
    Ready(Authorization, Option<Zeroizing<String>>),
    Failed,
}

impl Phase {
    fn authorized(target: Target, mut auth: EntraAuthSession) -> anyhow::Result<Self> {
        let credential = auth.take_refresh_credential();
        let profile = auth
            .profile_id()
            .context("Missing Microsoft Entra account identity.")?;
        let authorization = Authorization {
            profile_id: CString::new(profile)?,
            target,
            auth: Arc::new(auth),
        };
        Ok(Self::Ready(authorization, credential))
    }
}

#[derive(Default)]
pub(crate) struct CacheOptions<'a> {
    pub remember: bool,
    pub saved_profile: Option<&'a str>,
}

fn runtime() -> anyhow::Result<tokio::runtime::Runtime> {
    Ok(tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?)
}

fn is_loopback_redirect(redirect: &str) -> bool {
    // Compare the entire literal URI, not a URL parser's normalized endpoint.
    url::Url::parse(redirect)
        .ok()
        .and_then(|url| url.port())
        .is_some_and(|port| port > 1023 && redirect == format!("http://localhost:{port}/"))
}

impl SignIn {
    pub fn begin(
        host: String,
        username: String,
        setup: &str,
        redirect: String,
        broker: bool,
        tunnel: Tunnel,
        cache_options: CacheOptions<'_>,
    ) -> anyhow::Result<Self> {
        ensure!(
            matches!(
                redirect.as_str(),
                NATIVE_REDIRECT | RDC_REDIRECT | KAFES_REDIRECT
            ) || is_loopback_redirect(&redirect),
            "This build has an invalid Kafes Entra redirect URI."
        );
        ensure!(
            !broker || matches!(redirect.as_str(), RDC_REDIRECT | KAFES_REDIRECT),
            "Company Portal requires a native MSAL callback, not the browser redirect."
        );
        ensure!(setup.len() <= 32768, "The Entra setup is too long.");
        let mut enrollment: Enrollment = STANDARD
            .decode(setup)
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .context("Invalid Microsoft Entra PC identity.")?;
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
            "Use the Windows computer name, optionally followed by a port."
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
        let runtime = runtime()?;
        let (peer, setup) = match (&enrollment.issuer, &enrollment.server_key) {
            (Some(issuer), None) => {
                let issuer = STANDARD.decode(issuer).context("Invalid Entra issuer.")?;
                let peer = EntraPeer::new(
                    enrollment
                        .tenant
                        .as_deref()
                        .context("Missing Entra tenant.")?,
                    enrollment
                        .device
                        .as_deref()
                        .context("Missing Entra device.")?,
                    &issuer,
                )?;
                (peer, setup.to_owned())
            }
            (None, Some(key)) if key.starts_with("nodekey:") && key.len() == 72 => {
                let peer = runtime.block_on(async {
                    let (stream, _) = tunnel.clone().open(destination.port()).await?;
                    tokio::time::timeout(Duration::from_secs(15), discover_peer(stream, name))
                        .await
                        .context("Timed out checking the Entra PC over Tailcat.")?
                })?;
                enrollment.bind_device(&peer)?;
                (peer, STANDARD.encode(serde_json::to_vec(&enrollment)?))
            }
            _ => anyhow::bail!("Invalid Microsoft Entra PC identity."),
        };
        // Older exports used a nil UUID when no client was specified.
        let client = enrollment
            .client
            .as_deref()
            .map(Uuid::parse_str)
            .transpose()
            .context("Invalid Entra client ID.")?
            .filter(|id| !id.is_nil())
            .unwrap_or(CLIENT_ID);
        ensure!(
            !broker || client != CLIENT_ID,
            "The Windows App client is browser-only. Use a dedicated Kafes registration for Company Portal."
        );
        let trust = enrollment
            .issuer
            .as_deref()
            .or(enrollment.server_key.as_deref())
            .context("Missing Entra PC identity.")?;
        let remember = cache_options.remember;
        let cache = remember.then(|| {
            let cache = cache::Cache::new(&host, &username, &peer, client, trust);
            if broker { cache.for_broker() } else { cache }
        });
        let target = Target {
            host,
            username,
            tunnel,
        };
        let new_request = || -> anyhow::Result<EntraAuthorization> {
            let request = runtime.block_on(EntraAuthorization::begin_with_redirect_uri(
                &client.to_string(),
                &redirect,
                RdpResource::HostName(name.to_owned()),
            ))?;
            Ok(if remember {
                request.with_refreshable_peer_account(peer.clone(), &target.username)
            } else {
                request.with_peer_account(peer.clone(), &target.username)
            })
        };
        let renewed = if let (Some(cache), Some(profile)) = (&cache, cache_options.saved_profile)
            && let Some(credential) = cache.read(profile)?
        {
            runtime.block_on(new_request()?.try_refresh(&credential, profile))
                .context("Could not renew Microsoft sign-in. Check your connection or forget the saved sign-in.")?
        } else {
            None
        };
        let (url, phase) = if let Some(auth) = renewed {
            (CString::default(), Phase::authorized(target, auth)?)
        } else {
            let request = new_request()?;
            // The broker already handled user interaction. This second grant
            // binds the RDP token to IronRDP's own per-connection key.
            let mut url = request.authorization_url().clone();
            let pairs = request
                .authorization_url()
                .query_pairs()
                .filter(|(key, _)| !matches!(key.as_ref(), "response_mode" | "webauthn"));
            url.query_pairs_mut()
                .clear()
                .extend_pairs(pairs)
                .append_pair("response_mode", "query");
            if broker {
                url.query_pairs_mut().append_pair("prompt", "none");
            } else {
                // Only the interactive request should ask for WebAuthn. On
                // the broker path MSAL makes that request before this grant.
                url.query_pairs_mut().append_pair("webauthn", "1");
            }
            (
                CString::new(url.as_str())?,
                Phase::Pending(Box::new(request), target),
            )
        };
        Ok(Self {
            url,
            setup: CString::new(setup)?,
            redirect,
            broker,
            cache,
            phase,
        })
    }

    pub fn ready(&self) -> Option<&Authorization> {
        match &self.phase {
            Phase::Ready(auth, _) => Some(auth),
            _ => None,
        }
    }

    // Called once, only after the matching RDP session reports Connected.
    pub fn remember(&mut self) -> bool {
        let Phase::Ready(ready, credential) = &mut self.phase else {
            return false;
        };
        let Some(cache) = self.cache.take() else {
            return true;
        };
        let credential = credential.take();
        ready.profile_id.to_str().is_ok_and(|profile| {
            cache.save(profile, credential.as_ref().map(|value| value.as_str()))
        })
    }

    pub fn complete(&mut self, callback: &str) -> anyhow::Result<()> {
        // Consume the challenge even on error. A repeat callback must not revoke
        // a completed sign-in or invalidate its borrowed profile ID.
        let (request, target) = match std::mem::replace(&mut self.phase, Phase::Failed) {
            Phase::Pending(request, target) => (request, target),
            ended => {
                self.phase = ended;
                anyhow::bail!("This sign-in has already ended.");
            }
        };
        let code = authorization_code(callback, &self.redirect, self.broker, request.state())?;
        let state = request.state().to_owned();
        let auth = runtime()?.block_on(request.complete(&code, &state))
            .context("Microsoft Entra could not authorize RDP. Use the same work account and check the Kafes app permissions.")?;
        self.phase = Phase::authorized(target, auth)?;
        Ok(())
    }
}

/// Never echo the callback, authorization code, or provider error text to the UI or logs.
fn authorization_code(
    callback: &str,
    redirect: &str,
    broker: bool,
    expected_state: &str,
) -> anyhow::Result<String> {
    // Match the literal endpoint before parsing query values. macOS may add a
    // single slash to an empty custom-scheme authority path; never normalize
    // HTTPS redirects or accept arbitrary paths and dot segments.
    let mut suffix = callback
        .strip_prefix(redirect)
        .context("Invalid Microsoft sign-in response (unexpected endpoint).")?;
    if matches!(redirect, RDC_REDIRECT | KAFES_REDIRECT)
        && (suffix == "/" || suffix.starts_with("/?") || suffix.starts_with("/#"))
    {
        suffix = &suffix[1..];
    }
    ensure!(
        suffix.is_empty() || suffix.starts_with('?') || suffix.starts_with('#'),
        "Invalid Microsoft sign-in response (unexpected endpoint)."
    );
    ensure!(
        !suffix.contains('#'),
        "Invalid Microsoft sign-in response (unexpected fragment)."
    );
    let query = suffix
        .strip_prefix('?')
        .filter(|query| !query.is_empty())
        .context("Invalid Microsoft sign-in response (missing query).")?;
    let mut state = None;
    let mut code = None;
    let mut rejected = false;
    let mut needs_interaction = false;
    for (name, value) in url::form_urlencoded::parse(query.as_bytes()) {
        match name.as_ref() {
            "state" if state.is_none() => state = Some(value.into_owned()),
            "code" if code.is_none() => code = Some(value.into_owned()),
            "error"
                if matches!(
                    value.as_ref(),
                    "login_required"
                        | "interaction_required"
                        | "account_selection_required"
                        | "consent_required"
                ) =>
            {
                needs_interaction = true;
                rejected = true;
            }
            "state" | "code" | "error" => rejected = true,
            _ => {}
        }
    }
    ensure!(
        state.as_deref() == Some(expected_state),
        "Microsoft returned a response for a different sign-in."
    );
    ensure!(
        !needs_interaction || !broker,
        "Microsoft could not authorize RDP silently. Check browser SSO for this work account and the Kafes RDP permission."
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
    use url::Url;

    fn test_tunnel() -> Tunnel {
        Tunnel {
            helper: "/unused".into(),
            pairing: false,
            input: "unused".into(),
        }
    }

    async fn negotiate(stream: &mut tokio::io::DuplexStream, protocol: SecurityProtocol) {
        use ironrdp::pdu::nego::ResponseFlags;

        let mut bytes = [0; 19]; // TPKT, X.224 and RDP_NEG_REQ without a username cookie.
        stream.read_exact(&mut bytes).await.unwrap();
        let request = decode::<X224<ConnectionRequest>>(&bytes).unwrap().0;
        assert_eq!(request.protocol, SecurityProtocol::RDSAAD);
        assert!(request.nego_data.is_none());
        let reply = X224(ConnectionConfirm::Response {
            flags: ResponseFlags::empty(),
            protocol,
        });
        stream
            .write_all(&encode_vec(&reply).unwrap())
            .await
            .unwrap();
    }

    #[tokio::test]
    async fn discovery_stops_if_the_pc_selects_password_authentication() {
        let (client, mut server) = tokio::io::duplex(1024);
        let (result, ()) = tokio::join!(
            discover_peer(client, "desk-42"),
            negotiate(&mut server, SecurityProtocol::HYBRID)
        );
        assert!(result.is_err());
        assert_eq!(server.read(&mut [0; 1]).await.unwrap(), 0);
    }

    #[tokio::test]
    async fn discovery_says_so_if_the_connection_closes_without_an_answer() {
        let (client, mut server) = tokio::io::duplex(1024);
        let (result, ()) = tokio::join!(discover_peer(client, "desk-42"), async move {
            server.read_exact(&mut [0; 19]).await.unwrap();
        });
        let message = result.err().unwrap().to_string();
        assert!(message.contains("before the PC answered"), "{message}");
    }

    #[tokio::test]
    async fn discovery_binds_the_current_leaf_and_remembers_only_the_pc_identity()
    -> anyhow::Result<()> {
        use rcgen::{CertificateParams, DnType, ExtendedKeyUsagePurpose, KeyPair};
        use tokio_rustls::{TlsAcceptor, rustls};

        let tenant = "aed129f9-70d1-43d4-ac8a-83ad6196c584";
        let device = "1d9df62c-8ef8-4c7a-9d87-351776ab4186";
        let mut params = CertificateParams::default();
        params.distinguished_name.push(DnType::CommonName, device);
        params.distinguished_name.push(
            DnType::CustomDnType(vec![0, 9, 2342, 19200300, 100, 1, 25]),
            tenant,
        );
        params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
        let key = KeyPair::generate()?;
        let leaf = params.self_signed(&key)?;
        let config = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::aws_lc_rs::default_provider(),
        ))
        .with_safe_default_protocol_versions()?
        .with_no_client_auth()
        .with_single_cert(
            vec![leaf.der().clone()],
            rustls::pki_types::PrivatePkcs8KeyDer::from(key.serialize_der()).into(),
        )?;
        let (client, mut server) = tokio::io::duplex(16384);
        let (peer, closed) = tokio::join!(discover_peer(client, "desk-42"), async {
            negotiate(&mut server, SecurityProtocol::RDSAAD).await;
            let mut tls = TlsAcceptor::from(Arc::new(config)).accept(server).await?;
            // The probe sends close_notify without an RDP assertion.
            tls.read(&mut [0; 1]).await
        });
        let peer = peer.context("client discovery")?;
        assert_eq!(closed.context("server shutdown")?, 0);
        peer.verify(leaf.der())?;
        assert!(
            peer.verify(params.self_signed(&KeyPair::generate()?)?.der())
                .is_err()
        );

        let verified_client = "ae379fa3-6e36-420f-a19a-1b4e9887f914";
        for (old_tenant, old_device, expected) in [
            (tenant, device, Some(verified_client)),
            (tenant, tenant, None),
            (device, device, None),
        ] {
            let mut pasted: Enrollment = serde_json::from_value(serde_json::json!({
                "pc": "desk-42", "serverKey": format!("nodekey:{}", "a".repeat(64)),
                "previousClient": verified_client, "previousTenant": old_tenant, "previousDevice": old_device
            }))?;
            pasted.bind_device(&peer)?;
            assert_eq!(pasted.client.as_deref(), expected);
            assert_eq!(pasted.device.as_deref(), Some(device));
            assert!(!serde_json::to_string(&pasted)?.contains("previous"));
        }

        let mut saved: Enrollment = serde_json::from_value(serde_json::json!({
            "pc": "desk-42", "serverKey": format!("nodekey:{}", "a".repeat(64))
        }))?;
        saved.bind_device(&peer)?;
        assert_eq!(saved.tenant.as_deref(), Some(tenant));
        assert_eq!(saved.device.as_deref(), Some(device));
        assert!(saved.issuer.is_none());
        let renewed = params.self_signed(&KeyPair::generate()?)?;
        saved.bind_device(&EntraPeer::from_pinned_server(renewed.der())?)?;
        saved.device = Some(tenant.into());
        assert!(saved.bind_device(&peer).is_err());
        saved.device = Some(device.into());
        saved.tenant = Some(device.into());
        assert!(saved.bind_device(&peer).is_err());
        Ok(())
    }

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
            assert!(
                SignIn::begin(
                    pc.into(),
                    "user@example.com".into(),
                    &setup,
                    NATIVE_REDIRECT.into(),
                    false,
                    test_tunnel(),
                    CacheOptions::default()
                )
                .is_err()
            );
        }
        let mut flow = SignIn::begin(
            "desk-42:3392".into(),
            "user+tag@example.com".into(),
            &setup,
            NATIVE_REDIRECT.into(),
            false,
            test_tunnel(),
            CacheOptions::default(),
        )
        .unwrap();
        let url = Url::parse(flow.url.to_str().unwrap()).unwrap();
        assert_eq!(url.host_str(), Some("login.microsoftonline.com"));
        assert_eq!(url.path(), format!("/{tenant}/oauth2/v2.0/authorize"));
        let pairs: std::collections::HashMap<_, _> = url.query_pairs().into_owned().collect();
        assert_eq!(pairs["client_id"], CLIENT_ID.to_string());
        assert_eq!(pairs["webauthn"], "1");
        assert!(!pairs.contains_key("prompt"));
        assert_eq!(
            pairs["scope"],
            "ms-device-service://termsrv.wvd.microsoft.com/name/desk-42/user_impersonation openid profile"
        );
        assert_eq!(pairs["response_mode"], "query");
        assert_eq!(
            pairs["redirect_uri"],
            "https://login.microsoftonline.com/common/oauth2/nativeclient"
        );
        assert_eq!(pairs["login_hint"], "user+tag@example.com");
        assert_ne!(pairs["nonce"], pairs["state"]);
        assert_eq!(pairs["code_challenge_method"], "S256");
        assert!(!pairs.contains_key("code_verifier"));
        assert!(
            flow.complete(&format!("{NATIVE_REDIRECT}?state=wrong&code=unused"))
                .is_err()
        );
        assert!(flow.ready().is_none());
        assert!(
            flow.complete(&format!(
                "{NATIVE_REDIRECT}?state={}&code=unused",
                pairs["state"]
            ))
            .is_err()
        );
    }

    #[test]
    fn safari_uses_an_ephemeral_localhost_callback_only_in_browser_mode() {
        let issuer = rcgen::generate_simple_self_signed(vec!["issuer.example".into()]).unwrap();
        let setup = STANDARD.encode(
            serde_json::json!({
                "pc": "DESK-42",
                "device": "1d9df62c-8ef8-4c7a-9d87-351776ab4186",
                "tenant": "aed129f9-70d1-43d4-ac8a-83ad6196c584",
                "issuer": STANDARD.encode(issuer.cert.der()),
            })
            .to_string(),
        );
        let begin = |redirect: &str, broker| {
            SignIn::begin(
                "desk-42".into(),
                "user@example.com".into(),
                &setup,
                redirect.into(),
                broker,
                test_tunnel(),
                CacheOptions::default(),
            )
        };
        let redirect = "http://localhost:54321/";
        let flow = begin(redirect, false).unwrap();
        let url = Url::parse(flow.url.to_str().unwrap()).unwrap();
        let params: std::collections::HashMap<_, _> = url.query_pairs().into_owned().collect();
        assert_eq!(params["redirect_uri"], redirect);
        assert_eq!(params["webauthn"], "1");
        assert!(!params.contains_key("prompt"));
        assert_eq!(params["response_mode"], "query");
        assert_eq!(
            authorization_code(
                &format!("{redirect}?code=a%2Bb&state=s"),
                redirect,
                false,
                "s"
            )
            .unwrap(),
            "a+b"
        );
        assert!(
            authorization_code(
                &format!("{redirect}?code=x&state=wrong"),
                redirect,
                false,
                "s"
            )
            .is_err()
        );
        assert!(begin(redirect, true).is_err());
        for invalid in [
            "http://localhost/",
            "http://127.0.0.1:54321/",
            "http://localhost.example:54321/",
            "http://localhost:54321/other",
            "http://localhost:54321/?redirect=other",
            "http://localhost:54321/#fragment",
            "https://localhost:54321/",
            "http://user@localhost:54321/",
        ] {
            assert!(begin(invalid, false).is_err(), "{invalid}");
        }
    }

    #[test]
    fn broker_requires_a_dedicated_client_and_noninteractive_rdp_grant() {
        let issuer = rcgen::generate_simple_self_signed(vec!["issuer.example".into()]).unwrap();
        let client = "648ef59a-d466-4ad4-a587-0670980552a9";
        let begin = |registration: Uuid, redirect: &str, broker| {
            let setup = STANDARD.encode(
                serde_json::json!({
                    "pc": "DESK-42",
                    "tenant": "aed129f9-70d1-43d4-ac8a-83ad6196c584",
                    "device": "1d9df62c-8ef8-4c7a-9d87-351776ab4186",
                    "issuer": STANDARD.encode(issuer.cert.der()),
                    "client": registration.to_string(),
                })
                .to_string(),
            );
            SignIn::begin(
                "desk-42:3392".into(),
                "user@example.com".into(),
                &setup,
                redirect.into(),
                broker,
                test_tunnel(),
                CacheOptions::default(),
            )
        };
        assert!(
            begin(CLIENT_ID, RDC_REDIRECT, true)
                .err()
                .unwrap()
                .to_string()
                .contains("Windows App client is browser-only")
        );
        assert!(begin(CLIENT_ID, NATIVE_REDIRECT, true).is_err());
        for redirect in [RDC_REDIRECT, KAFES_REDIRECT] {
            let browser = begin(CLIENT_ID, redirect, false).unwrap();
            let url = Url::parse(browser.url.to_str().unwrap()).unwrap();
            let params: std::collections::HashMap<_, _> = url.query_pairs().into_owned().collect();
            assert_eq!(params["webauthn"], "1");
            assert!(!params.contains_key("prompt"));
            assert_eq!(params["redirect_uri"], redirect);
            assert_eq!(params["client_id"], CLIENT_ID.to_string());
            let callback = format!("{redirect}?state=s&error=login_required");
            assert!(authorization_code(&callback, redirect, false, "s").is_err());
            assert!(
                authorization_code(&callback, redirect, true, "s")
                    .unwrap_err()
                    .to_string()
                    .contains("SSO")
            );
        }
        let flow = begin(Uuid::parse_str(client).unwrap(), RDC_REDIRECT, true).unwrap();
        let url = Url::parse(flow.url.to_str().unwrap()).unwrap();
        let params: std::collections::HashMap<_, _> = url.query_pairs().into_owned().collect();
        assert_eq!(params["prompt"], "none");
        assert!(!params.contains_key("webauthn"));
        assert_eq!(params["client_id"], client);
        assert_eq!(params["redirect_uri"], flow.redirect);
        assert_eq!(flow.redirect, RDC_REDIRECT);
        assert_eq!(params["code_challenge_method"], "S256");
        for redirect in [
            NATIVE_REDIRECT,
            KAFES_REDIRECT,
            "msauth.com.microsoft.rdc.macos://auth/extra",
        ] {
            let callback = format!("{redirect}?code=x&state=s");
            assert!(authorization_code(&callback, &flow.redirect, true, "s").is_err());
        }
        let callback = format!("{}?code=x&state=s", flow.redirect);
        assert_eq!(
            authorization_code(&callback, &flow.redirect, true, "s").unwrap(),
            "x"
        );
        let own = begin(Uuid::parse_str(client).unwrap(), KAFES_REDIRECT, true).unwrap();
        assert_eq!(own.redirect, KAFES_REDIRECT);
        assert!(
            Url::parse(own.url.to_str().unwrap())
                .unwrap()
                .query_pairs()
                .any(|(key, value)| key == "prompt" && value == "none")
        );
    }

    #[test]
    fn callbacks_require_one_code_and_matching_state_on_the_exact_redirect() {
        for (redirect, other) in [
            (NATIVE_REDIRECT, RDC_REDIRECT),
            (RDC_REDIRECT, NATIVE_REDIRECT),
            (KAFES_REDIRECT, RDC_REDIRECT),
        ] {
            let callback = format!("{redirect}?code=a%2Bb&state=one");
            assert_eq!(
                authorization_code(&callback, redirect, false, "one").unwrap(),
                "a+b"
            );
            assert!(authorization_code(&callback, other, false, "one").is_err());
            for query in [
                "code=x&state=one#another",
                "code=x&state=one&code=y",
                "code=x&state=one&state=two",
                "code=x&state=one&error=denied",
                "code=x&state=two",
                "code=x",
                "code=&state=one",
            ] {
                assert!(
                    authorization_code(&format!("{redirect}?{query}"), redirect, false, "one")
                        .is_err()
                );
            }
        }
        for endpoint in [
            "com.microsoft.rdc.macos://auth",
            "msauth.com.microsoft.rdc.macos://auth//",
            "msauth.com.microsoft.rdc.macos://auth.example.org",
            "msauth.com.microsoft.rdc.macos://auth:443",
            "http://login.microsoftonline.com/common/oauth2/nativeclient",
            "https://login.microsoftonline.com.example.org/common/oauth2/nativeclient",
            "https://login.microsoftonline.com:8443/common/oauth2/nativeclient",
            "https://login.microsoftonline.com/common/oauth2/other/../nativeclient",
            "https://login.microsoftonline.com/common/oauth2/nativeclient/extra",
            "https://login.microsoftonline.com/common/oauth2/nativeclient/",
        ] {
            for redirect in [NATIVE_REDIRECT, RDC_REDIRECT, KAFES_REDIRECT] {
                assert!(
                    authorization_code(
                        &format!("{endpoint}?code=x&state=one"),
                        redirect,
                        false,
                        "one"
                    )
                    .is_err()
                );
            }
        }
    }

    #[test]
    fn system_callbacks_accept_macos_empty_path_and_report_safe_shapes() {
        for redirect in [RDC_REDIRECT, KAFES_REDIRECT] {
            let callback = format!("{redirect}/?code=private-code&state=private-state");
            assert_eq!(
                authorization_code(&callback, redirect, false, "private-state").unwrap(),
                "private-code"
            );
            assert_eq!(
                authorization_code(&callback, redirect, false, "other")
                    .unwrap_err()
                    .to_string(),
                "Microsoft returned a response for a different sign-in."
            );
        }
        for (callback, expected) in [
            (
                format!("{RDC_REDIRECT}/?code=private-code&state=private-state"),
                "valid",
            ),
            (
                format!("{RDC_REDIRECT}/extra?code=private-code&state=private-state"),
                "endpoint",
            ),
            (format!("{RDC_REDIRECT}/"), "query"),
            (
                format!("{RDC_REDIRECT}/#code=private-code&state=private-state"),
                "fragment",
            ),
            (
                format!("{RDC_REDIRECT}/?code=private-code&state=private-state#private-fragment"),
                "fragment",
            ),
        ] {
            let result = authorization_code(&callback, RDC_REDIRECT, false, "private-state");
            if expected == "valid" {
                assert!(result.is_ok());
            } else {
                let message = result.unwrap_err().to_string();
                assert!(message.contains(expected), "{message}");
                assert!(!message.contains("private"), "{message}");
            }
        }
    }

    #[test]
    fn an_authorized_session_cannot_be_retargeted_or_downgraded() {
        use crate::keymap::CommandKey;
        use crate::session::{ClipboardMode, Mode};
        use crate::trust::ServerTrust;
        use crate::windows::Rect;
        use ironrdp_client::entra::EntraPopKey;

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
            target: Target {
                tunnel: test_tunnel(),
                host: "pc".into(),
                username: "user@example.com".into(),
            },
            auth: Arc::new(auth),
        };
        let mut settings = Settings {
            host: authorization.target.host.clone(),
            entra: Some(authorization.clone()),
            username: authorization.target.username.clone(),
            password: String::new(),
            domain: None,
            tailcat: Some(test_tunnel()),
            desktop_width: 1600,
            desktop_height: 900,
            scale_percent: 100,
            mode: Mode::Apps {
                work_area: Rect {
                    width: 1600,
                    height: 900,
                    ..Rect::default()
                },
                launch: None,
            },
            command_key: CommandKey::Control,
            clipboard: ClipboardMode::Off,
            audio: false,
            remove_echo: false,
            video: false,
            window_pictures: false,
            sharing: crate::session::Sharing {
                microphone: true,
                camera: true,
                printer: true,
                ..Default::default()
            },
            keyboard_layout: 0x0409,
            insecure: false,
            server_trust: ServerTrust::FirstUse,
        };
        let trust = crate::trust::TrustGuard::new(ServerTrust::FirstUse);
        let (config, _) = crate::session::build_config(&settings, &trust, None).unwrap();
        assert!(config.channels().audio_capture);
        assert!(config.channels().rdpdr.printers);
        assert!(config.connector().enable_tls);
        assert!(!config.connector().enable_credssp);
        assert!(config.certificate_validation_callback().is_none());
        assert!(authorization.is_current());
        settings.mode = Mode::Desktop;
        // How long to wait for the PC is no part of the sign-in.
        settings.tailcat.as_mut().unwrap().pairing = true;
        let (desktop, _) = crate::session::build_config(&settings, &trust, None).unwrap();
        assert!(!desktop.connector().remote_application_mode);
        assert!(desktop.connector().enable_tls);
        assert!(!desktop.connector().enable_credssp);
        settings.insecure = true;
        assert!(crate::session::build_config(&settings, &trust, None).is_err());
        settings.insecure = false;
        settings.password = "unused".into();
        assert!(crate::session::build_config(&settings, &trust, None).is_err());
        settings.password.clear();
        settings.host = "another".into();
        assert!(crate::session::build_config(&settings, &trust, None).is_err());
        settings.host = authorization.target.host.clone();
        settings.tailcat.as_mut().unwrap().input = "different".into();
        assert!(crate::session::build_config(&settings, &trust, None).is_err());
        settings.tailcat = None;
        assert!(crate::session::build_config(&settings, &trust, None).is_err());
    }
}
