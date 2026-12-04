//! Which TLS certificate a session accepts from the server.
//!
//! Windows signs its Remote Desktop certificate itself, so no certificate authority vouches
//! for it. Kafes trusts the certificate a server presents the first time and remembers its
//! fingerprint; a later connection that presents another certificate stops before the
//! password is sent, and the app asks the person whether to trust the new one.

use std::sync::{Arc, Mutex, PoisonError};

use sha2::{Digest as _, Sha256};
use tracing::{info, warn};

/// The certificates a session accepts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ServerTrust {
    /// Nothing is known about the server yet: accept the certificate it presents.
    FirstUse,
    /// Only a certificate that a root the Mac trusts issued for the host name.
    Authority,
    /// Only the certificate with this SHA-256 fingerprint, as 64 lowercase hex digits,
    /// or a certificate as for [`ServerTrust::Authority`].
    Fingerprint(String),
}

impl ServerTrust {
    /// Trust in the certificate with SHA-256 fingerprint `hex`, in either case.
    pub fn fingerprint(hex: &str) -> anyhow::Result<Self> {
        anyhow::ensure!(
            hex.len() == 64 && hex.bytes().all(|byte| byte.is_ascii_hexdigit()),
            "a certificate fingerprint is 64 hex digits"
        );
        Ok(Self::Fingerprint(hex.to_ascii_lowercase()))
    }
}

/// The SHA-256 fingerprint of a DER-encoded certificate, as 64 lowercase hex digits.
pub fn fingerprint(certificate_der: &[u8]) -> String {
    Sha256::digest(certificate_der)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

/// A certificate check that IronRDP calls when the platform cannot validate a server
/// certificate: the leaf certificate in DER, the endpoint and the validation error.
pub(crate) type CertificateCheck = Arc<dyn Fn(&[u8], &str, &str) -> bool + Send + Sync>;

/// The trust of one session, shared by the TLS handshakes of its connections and the
/// session, which reports the outcome. Reconnects check against what the first
/// connection accepted.
#[derive(Debug, Clone)]
pub(crate) struct TrustGuard(Arc<Mutex<GuardState>>);

#[derive(Debug)]
struct GuardState {
    trust: ServerTrust,
    /// The fingerprint of a certificate the guard refused.
    refused: Option<String>,
}

impl TrustGuard {
    pub(crate) fn new(trust: ServerTrust) -> Self {
        Self(Arc::new(Mutex::new(GuardState {
            trust,
            refused: None,
        })))
    }

    fn state(&self) -> std::sync::MutexGuard<'_, GuardState> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Decides on a certificate the platform could not validate.
    pub(crate) fn check(&self, certificate_der: &[u8]) -> bool {
        let presented = fingerprint(certificate_der);
        let mut state = self.state();
        let accepted = match &state.trust {
            ServerTrust::FirstUse => {
                info!(fingerprint = %presented, "Trusting the server certificate on first use");
                state.trust = ServerTrust::Fingerprint(presented.clone());
                true
            }
            ServerTrust::Authority => false,
            ServerTrust::Fingerprint(expected) => *expected == presented,
        };
        if !accepted {
            warn!(fingerprint = %presented, "Refused a server certificate that is not the trusted one");
            state.refused = Some(presented);
        }
        accepted
    }

    pub(crate) fn certificate_check(&self) -> CertificateCheck {
        let guard = self.clone();
        Arc::new(move |certificate_der, _endpoint, _error| guard.check(certificate_der))
    }

    /// The trust to remember once connected. A connection that never needed [`Self::check`]
    /// had a certificate the platform validated.
    pub(crate) fn connected(&self) -> ServerTrust {
        let mut state = self.state();
        if state.trust == ServerTrust::FirstUse {
            state.trust = ServerTrust::Authority;
        }
        state.trust.clone()
    }

    /// The fingerprint of the certificate the guard refused, if it refused one.
    pub(crate) fn refused(&self) -> Option<String> {
        self.state().refused.clone()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fingerprint_is_lowercase_sha256_hex() {
        assert_eq!(
            fingerprint(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn fingerprint_trust_needs_64_hex_digits_and_ignores_case() {
        let upper = "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD";
        assert_eq!(
            ServerTrust::fingerprint(upper).unwrap(),
            ServerTrust::Fingerprint(fingerprint(b"abc"))
        );
        assert!(ServerTrust::fingerprint("").is_err());
        assert!(ServerTrust::fingerprint(&upper[1..]).is_err());
        assert!(ServerTrust::fingerprint(&upper.replace('A', "g")).is_err());
    }

    #[test]
    fn first_use_accepts_one_certificate_and_then_only_that_one() {
        let guard = TrustGuard::new(ServerTrust::FirstUse);
        assert!(guard.check(b"first"));
        assert!(
            guard.check(b"first"),
            "a reconnect presents the same certificate"
        );
        assert_eq!(guard.refused(), None);

        assert!(!guard.check(b"second"));
        assert_eq!(guard.refused(), Some(fingerprint(b"second")));
        assert_eq!(
            guard.connected(),
            ServerTrust::Fingerprint(fingerprint(b"first"))
        );
    }

    #[test]
    fn remembered_fingerprint_accepts_only_its_certificate() {
        let guard = TrustGuard::new(ServerTrust::Fingerprint(fingerprint(b"known")));
        assert!(guard.check(b"known"));
        assert_eq!(guard.refused(), None);
        assert!(!guard.check(b"other"));
        assert_eq!(guard.refused(), Some(fingerprint(b"other")));
    }

    #[test]
    fn authority_trust_refuses_every_certificate_the_platform_did_not_validate() {
        let guard = TrustGuard::new(ServerTrust::Authority);
        assert!(!guard.check(b"self-signed"));
        assert_eq!(guard.refused(), Some(fingerprint(b"self-signed")));
    }

    #[test]
    fn first_use_without_a_check_means_the_platform_validated_the_certificate() {
        let guard = TrustGuard::new(ServerTrust::FirstUse);
        assert_eq!(guard.connected(), ServerTrust::Authority);
        assert!(
            !guard.check(b"self-signed"),
            "a reconnect may not fall back to a certificate nobody vouches for"
        );
    }

    #[test]
    fn certificate_check_shares_the_guard() {
        let guard = TrustGuard::new(ServerTrust::FirstUse);
        let check = guard.certificate_check();
        assert!(check(b"first", "host:3389", "unknown issuer"));
        assert!(!check(b"second", "host:3389", "unknown issuer"));
        assert_eq!(guard.refused(), Some(fingerprint(b"second")));
    }
}
