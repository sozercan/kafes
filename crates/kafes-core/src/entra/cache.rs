//! The login Keychain stores only an opaque renewal credential and its binding.
//! Replacing a PC overwrites the same slot after a successful RDP connection.

use anyhow::Context as _;
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use ironrdp_client::entra::EntraPeer;
use security_framework::passwords::{
    delete_generic_password, get_generic_password, set_generic_password,
};
use security_framework_sys::base::errSecItemNotFound;
use sha2::{Digest as _, Sha256};
use uuid::Uuid;
use zeroize::Zeroizing;

#[cfg(not(test))]
const SERVICE: &str = "com.microsoft.rdc.macos.Entra";
#[cfg(test)]
const SERVICE: &str = "com.microsoft.rdc.macos.Entra.Tests";

fn account(host: &str, username: &str) -> String {
    let identity = format!(
        "{}\0{}",
        host.to_ascii_lowercase(),
        username.to_ascii_lowercase()
    );
    URL_SAFE_NO_PAD.encode(Sha256::digest(identity))
}

pub(super) fn forget(host: &str, username: &str) -> bool {
    forget_status(host, username) == 0
}

pub(super) fn forget_status(host: &str, username: &str) -> i32 {
    removal_status(delete_generic_password(SERVICE, &account(host, username)))
}

fn remove(slot: &str) -> bool {
    removal_status(delete_generic_password(SERVICE, slot)) == 0
}

fn removal_status(result: security_framework::base::Result<()>) -> i32 {
    match result {
        Ok(()) => 0,
        Err(error) if error.code() == errSecItemNotFound => 0,
        Err(error) => error.code(),
    }
}

pub(super) struct Cache {
    slot: String,
    binding: Sha256,
}

impl Cache {
    pub(super) fn new(host: &str, user: &str, peer: &EntraPeer, client: Uuid, trust: &str) -> Self {
        let slot = account(host, user);
        // Bind the tenant, device and trusted server key or issuer, not the rotating leaf.
        let binding = Sha256::new()
            .chain_update(&slot)
            .chain_update(peer.tenant_id().as_bytes())
            .chain_update(peer.device_id().as_bytes())
            .chain_update(client.as_bytes())
            .chain_update(trust);
        Self { slot, binding }
    }

    // A browser credential must never skip the first broker sign-in, even
    // when both modes use the same tenant, app registration and work account.
    pub(super) fn for_broker(mut self) -> Self {
        self.binding = self.binding.chain_update(b"\0broker");
        self
    }

    fn tag(&self, profile: &str) -> [u8; 32] {
        self.binding
            .clone()
            .chain_update([0])
            .chain_update(profile)
            .finalize()
            .into()
    }

    pub(super) fn read(&self, profile: &str) -> anyhow::Result<Option<Zeroizing<String>>> {
        let data = match get_generic_password(SERVICE, &self.slot) {
            Ok(data) => Zeroizing::new(data),
            Err(e) if e.code() == errSecItemNotFound => return Ok(None),
            Err(_) => anyhow::bail!(
                "Could not read the saved Microsoft sign-in. Unlock Keychain and try again."
            ),
        };
        let Some(secret) = data.strip_prefix(self.tag(profile).as_slice()) else {
            return Ok(None);
        };
        let value = std::str::from_utf8(secret).context("Invalid saved Microsoft sign-in.")?;
        Ok(Some(Zeroizing::new(value.to_owned())))
    }

    pub(super) fn save(&self, profile: &str, credential: Option<&str>) -> bool {
        let Some(credential) = credential else {
            // An interactive grant without offline access supersedes any previous grant.
            return remove(&self.slot);
        };
        let mut data = Zeroizing::new(Vec::with_capacity(32 + credential.len()));
        data.extend_from_slice(&self.tag(profile));
        data.extend_from_slice(credential.as_bytes());
        set_generic_password(SERVICE, &self.slot, &data).is_ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const TENANT: &str = "52b2fcb2-eb2f-42ee-b548-3028953e6d8d";
    const DEVICE: &str = "6901cee4-adbc-45eb-a743-df38eb64910e";
    const CLIENT: Uuid = uuid::uuid!("d2471654-85d1-483f-b0ea-bede1fc6230e");

    #[test]
    fn keychain_removal_preserves_failure_status_but_treats_missing_as_success() {
        use security_framework::base::Error;
        use security_framework_sys::base::errSecAuthFailed;

        assert_eq!(removal_status(Ok(())), 0);
        assert_eq!(removal_status(Err(Error::from_code(errSecItemNotFound))), 0);
        for code in [-25308, errSecAuthFailed] {
            assert_eq!(removal_status(Err(Error::from_code(code))), code);
        }
    }

    #[test]
    fn only_the_same_pc_account_registration_and_trust_can_renew() -> anyhow::Result<()> {
        let root = rcgen::generate_simple_self_signed(vec!["issuer.example".to_owned()])?;
        let peer = EntraPeer::new(TENANT, DEVICE, root.cert.der())?;
        let changed_tenant = EntraPeer::new(DEVICE, DEVICE, root.cert.der())?;
        let changed_device = EntraPeer::new(TENANT, TENANT, root.cert.der())?;
        let make = |pc, user, peer, client, key| Cache::new(pc, user, peer, client, key);
        let saved = make("pc:3389", "a@example.com", &peer, CLIENT, "key");
        let tag = saved.tag("subject");
        assert_eq!(
            tag,
            make("PC:3389", "A@example.com", &peer, CLIENT, "key").tag("subject")
        );
        assert_ne!(tag, saved.tag("reassigned"));
        assert_ne!(
            tag,
            make("pc:3389", "a@example.com", &peer, CLIENT, "key")
                .for_broker()
                .tag("subject")
        );
        for other in [
            make("pc:3390", "a@example.com", &peer, CLIENT, "key"),
            make("pc:3389", "b@example.com", &peer, CLIENT, "key"),
            make("pc:3389", "a@example.com", &changed_tenant, CLIENT, "key"),
            make("pc:3389", "a@example.com", &changed_device, CLIENT, "key"),
            make(
                "pc:3389",
                "a@example.com",
                &peer,
                Uuid::parse_str(TENANT)?,
                "key",
            ),
            make("pc:3389", "a@example.com", &peer, CLIENT, "replacement"),
        ] {
            assert_ne!(tag, other.tag("subject"));
        }
        Ok(())
    }

    #[test]
    #[ignore = "Uses the local login Keychain with a temporary test account"]
    fn keychain_saves_rotates_and_forgets_one_account() -> anyhow::Result<()> {
        let root = rcgen::generate_simple_self_signed(vec!["issuer.example".to_owned()])?;
        let peer = EntraPeer::new(TENANT, DEVICE, root.cert.der())?;
        const TEST_PC: &str = "KAFES_KEYCHAIN_TEST_PC";
        let user = "test@example.invalid";
        if let Ok(host) = std::env::var(TEST_PC) {
            let reopened = Cache::new(&host, user, &peer, CLIENT, "key");
            let stored = reopened
                .read("profile")?
                .context("missing test item after relaunch")?;
            assert!(reopened.read("different")?.is_none());
            if std::env::var_os("KAFES_TEST_FORGET").is_some() {
                assert!(*stored == "test-nonce\nrotated");
                assert!(reopened.save("profile", None));
                assert!(reopened.read("profile")?.is_none());
                assert!(reopened.save("profile", Some("test-nonce\nfinal")));
                assert!(forget(&host, user));
                assert!(reopened.read("profile")?.is_none());
                assert!(forget(&host, user));
            } else {
                assert!(*stored == "test-nonce\ntest-refresh");
                assert!(reopened.save("profile", Some("test-nonce\nrotated")));
            }
            return Ok(());
        }
        let host = format!(
            "test-{}",
            URL_SAFE_NO_PAD.encode(Sha256::digest(root.cert.der()))
        );
        let cache = Cache::new(&host, user, &peer, CLIENT, "key");
        assert!(cache.read("profile")?.is_none());
        assert!(cache.save("profile", Some("test-nonce\ntest-refresh")));
        let mut launch = std::process::Command::new(std::env::current_exe()?);
        launch
            .args([
                "--ignored",
                "--exact",
                std::thread::current().name().unwrap(),
            ])
            .env(TEST_PC, &host)
            .env_remove("KAFES_TEST_FORGET");
        let rotate = launch.status()?;
        let forget = launch.env("KAFES_TEST_FORGET", "1").status()?;
        assert!(rotate.success() && forget.success());
        Ok(())
    }
}
