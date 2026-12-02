//! Host-authorized credential enrollment and WebAuthn passkey authentication.

use std::{
    collections::{HashMap, VecDeque},
    path::Path,
    sync::{Mutex, MutexGuard},
};

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use chrono::{DateTime, TimeDelta, Utc};
use ring::{
    digest::{SHA256, digest},
    rand::{SecureRandom, SystemRandom},
};
use url::Url;
use uuid::Uuid;
use webauthn_rs::prelude::{PasskeyAuthentication, PasskeyRegistration, Webauthn, WebauthnBuilder};
use zeroize::Zeroizing;

mod devices;
mod discoverable;
mod invitations;
mod migration;
mod storage;
mod wire;

pub use devices::{DeviceInfo, DevicePoll, DeviceStart};
pub use discoverable::DiscoverableResult;
pub use invitations::IssuedInvitation;
pub use migration::LegacyMigration;
use storage::{Credential, Store, User};
pub use webauthn_rs::prelude::{
    CreationChallengeResponse, PublicKeyCredential, RegisterPublicKeyCredential,
    RequestChallengeResponse,
};

const CEREMONY_TTL: TimeDelta = TimeDelta::seconds(300);
const SESSION_TTL: TimeDelta = TimeDelta::hours(8);
const MAX_PENDING: usize = 256;
const MAX_SESSIONS: usize = 1024;
const MAX_STARTS_PER_MINUTE: usize = 60;

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum PasskeyError {
    #[error("passkeys require an HTTPS DNS origin or HTTP localhost, without a path")]
    InvalidOrigin,
    #[error("passkey store belongs to a different origin")]
    OriginMismatch,
    #[error("passkey store unavailable")]
    StoreUnavailable,
    #[error("passkey store requires explicit migration")]
    MigrationRequired,
    #[error("legacy passkey store contains unsupported credential data")]
    MigrationUnsupported,
    #[error("a current passkey store already exists")]
    MigrationConflict,
    #[error("invalid passkey request")]
    InvalidRequest,
    #[error("passkey verification failed")]
    Unauthorized,
    #[error("passkey ceremony expired or already used")]
    Expired,
    #[error("passkey capacity reached")]
    Capacity,
    #[error("passkey user or credential not found")]
    NotFound,
}

/// A server-side ceremony identifier and the corresponding client challenge.
pub struct PasskeyChallenge<T> {
    pub ceremony_id: String,
    pub response: T,
}

/// One-time delivery of a new session credential.
pub struct PasskeySession {
    pub token: Zeroizing<String>,
    pub expires_at: DateTime<Utc>,
    pub user_id: Uuid,
    pub credential_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PasskeyUser {
    pub id: Uuid,
    pub name: String,
    pub enabled: bool,
}

/// A local passkey service with a pinned relying party and ephemeral ceremonies.
///
/// The host authorizes enrollment before calling `begin_registration`.
/// Session or invitation transport is supplied by the server integration.
/// Filesystem operations are synchronous and belong off the async executor.
pub struct PasskeyService {
    origin: String,
    webauthn: Webauthn,
    store: Store,
    runtime: Mutex<Runtime>,
}

impl PasskeyService {
    pub fn new(home: &Path, origin: &str) -> Result<Self, PasskeyError> {
        let origin = validate_origin(origin)?;
        let rp_id = origin.domain().ok_or(PasskeyError::InvalidOrigin)?;
        let webauthn = WebauthnBuilder::new(rp_id, &origin)
            .and_then(|builder| builder.rp_name("Noko").build())
            .map_err(|_| PasskeyError::InvalidOrigin)?;
        let origin = origin.origin().ascii_serialization();
        let store = Store::new(home, &origin)?;
        store.read()?;
        Ok(Self {
            origin,
            webauthn,
            store,
            runtime: Mutex::new(Runtime::default()),
        })
    }

    /// Import a trusted Riela V1 store with ES256, ES384, or supported RS256 keys.
    ///
    /// Stop the legacy service first so that its later revocations cannot diverge
    /// from the imported snapshot. Legacy enrollment invitations must be reissued.
    pub fn migrate_legacy(home: &Path, origin: &str) -> Result<LegacyMigration, PasskeyError> {
        let origin = validate_origin(origin)?.origin().ascii_serialization();
        Store::new(home, &origin)?.migrate_legacy()
    }

    /// Create or look up an enabled user at the host administration boundary.
    pub fn provision_user(&self, name: &str) -> Result<PasskeyUser, PasskeyError> {
        let name = name.trim();
        if !storage::valid_name(name) {
            return Err(PasskeyError::InvalidRequest);
        }
        self.store.change(|state| {
            let count = state.users.len();
            let user = state.provision(name)?.public();
            Ok((user, state.users.len() != count))
        })
    }

    /// List enabled and revoked users without credential data, sorted by name.
    pub fn users(&self) -> Result<Vec<PasskeyUser>, PasskeyError> {
        let mut users: Vec<_> = self.store.read()?.users.iter().map(User::public).collect();
        users.sort_by(|a, b| a.name.cmp(&b.name));
        Ok(users)
    }

    /// Look up a user, including revoked users, by exact name.
    pub fn user_by_name(&self, name: &str) -> Result<Option<PasskeyUser>, PasskeyError> {
        Ok(self
            .store
            .read()?
            .users
            .iter()
            .find(|user| user.name == name)
            .map(User::public))
    }

    /// Start one host-authorized enrollment for an enabled user.
    pub fn begin_registration(
        &self,
        user_id: Uuid,
        now: DateTime<Utc>,
    ) -> Result<PasskeyChallenge<CreationChallengeResponse>, PasskeyError> {
        let mut runtime = self.runtime()?;
        runtime.admit_start(now)?;
        let state = self.store.read()?;
        let user = state.enabled_user(user_id)?;
        let (response, registration) = self.registration_challenge(user)?;
        let ceremony_id = runtime.begin(
            now,
            user.id,
            CeremonyKind::Registration {
                state: registration,
                invitation: None,
            },
        )?;
        Ok(PasskeyChallenge {
            ceremony_id,
            response,
        })
    }

    fn registration_challenge(
        &self,
        user: &User,
    ) -> Result<(CreationChallengeResponse, PasskeyRegistration), PasskeyError> {
        if user.credentials.len() >= storage::MAX_CREDENTIALS {
            return Err(PasskeyError::Capacity);
        }
        let excluded = user
            .credentials
            .iter()
            .map(|credential| credential.key.cred_id().clone())
            .collect();
        self.webauthn
            .start_passkey_registration(user.id, &user.name, &user.name, Some(excluded))
            .map_err(|_| PasskeyError::Unauthorized)
    }

    /// Finish a registration once; only a verified upstream passkey is stored.
    pub fn finish_registration(
        &self,
        ceremony_id: &str,
        response: &RegisterPublicKeyCredential,
        now: DateTime<Utc>,
    ) -> Result<PasskeySession, PasskeyError> {
        let mut runtime = self.runtime()?;
        let pending = runtime.take(ceremony_id, now)?;
        let CeremonyKind::Registration {
            state: registration,
            invitation,
        } = pending.kind
        else {
            return Err(PasskeyError::InvalidRequest);
        };
        runtime.admit_session(now)?;
        let flags = wire::registration(response, &self.origin)?;
        let key = self
            .webauthn
            .finish_passkey_registration(response, &registration)
            .map_err(|_| PasskeyError::Unauthorized)?;
        if key.cred_id().as_slice() != response.raw_id {
            return Err(PasskeyError::Unauthorized);
        }
        let credential_id = URL_SAFE_NO_PAD.encode(&response.raw_id);
        let session = runtime.prepare_session(now, pending.user_id, credential_id.clone())?;
        self.store.change(|state| {
            if let Some(digest) = invitation.as_deref() {
                invitations::consume(state, digest, pending.user_id, now)?;
            }
            if state
                .users
                .iter()
                .any(|user| user.credentials.iter().any(|key| key.id == credential_id))
            {
                return Err(PasskeyError::Unauthorized);
            }
            let user = state.enabled_user_mut(pending.user_id)?;
            if user.credentials.len() >= storage::MAX_CREDENTIALS {
                return Err(PasskeyError::Capacity);
            }
            user.credentials.push(Credential {
                id: credential_id,
                key,
                revoked: false,
                sign_count: flags.counter,
                backup_eligible: flags.backup_eligible,
                legacy_user_handle: None,
            });
            Ok(((), true))
        })?;
        Ok(runtime.commit_session(session))
    }

    /// Start authentication for an enabled user with at least one usable key.
    pub fn begin_authentication(
        &self,
        user_id: Uuid,
        now: DateTime<Utc>,
    ) -> Result<PasskeyChallenge<RequestChallengeResponse>, PasskeyError> {
        let mut runtime = self.runtime()?;
        self.start_authentication(&mut runtime, user_id, now, None)
    }

    fn start_authentication(
        &self,
        runtime: &mut Runtime,
        user_id: Uuid,
        now: DateTime<Utc>,
        device_id: Option<String>,
    ) -> Result<PasskeyChallenge<RequestChallengeResponse>, PasskeyError> {
        runtime.admit_start(now)?;
        let state = self.store.read()?;
        let user = state.enabled_user(user_id)?;
        let keys: Vec<_> = user
            .credentials
            .iter()
            .filter(|record| !record.revoked)
            .map(|record| record.key.clone())
            .collect();
        if keys.is_empty() {
            return Err(PasskeyError::Unauthorized);
        }
        let (response, authentication) = self
            .webauthn
            .start_passkey_authentication(&keys)
            .map_err(|_| PasskeyError::Unauthorized)?;
        let ceremony_id = runtime.begin(
            now,
            user.id,
            CeremonyKind::Authentication {
                state: authentication,
                device_id,
            },
        )?;
        Ok(PasskeyChallenge {
            ceremony_id,
            response,
        })
    }

    /// Consume the ceremony, verify the assertion, then update the live counter
    /// under the durable lock before publishing a session.
    pub fn finish_authentication(
        &self,
        ceremony_id: &str,
        response: &PublicKeyCredential,
        now: DateTime<Utc>,
    ) -> Result<PasskeySession, PasskeyError> {
        let mut runtime = self.runtime()?;
        let pending = runtime.take(ceremony_id, now)?;
        let CeremonyKind::Authentication {
            state: authentication,
            device_id: None,
        } = pending.kind
        else {
            return Err(PasskeyError::InvalidRequest);
        };
        runtime.admit_session(now)?;
        let credential_id = self.verify_assertion(pending.user_id, &authentication, response)?;
        let session = runtime.prepare_session(now, pending.user_id, credential_id)?;
        Ok(runtime.commit_session(session))
    }

    fn verify_assertion(
        &self,
        user_id: Uuid,
        authentication: &PasskeyAuthentication,
        response: &PublicKeyCredential,
    ) -> Result<String, PasskeyError> {
        let flags = wire::assertion(response, &self.origin)?;
        let verified = self
            .webauthn
            .finish_passkey_authentication(response, authentication)
            .map_err(|_| PasskeyError::Unauthorized)?;
        if !verified.user_verified()
            || verified.cred_id().as_slice() != response.raw_id
            || verified.counter() != flags.counter
            || verified.backup_eligible() != flags.backup_eligible
        {
            return Err(PasskeyError::Unauthorized);
        }
        let credential_id = URL_SAFE_NO_PAD.encode(&response.raw_id);
        self.store.change(|state| {
            let credential = state
                .enabled_user_mut(user_id)?
                .credentials
                .iter_mut()
                .find(|key| key.id == credential_id && !key.revoked)
                .ok_or(PasskeyError::Unauthorized)?;
            let expected_handle = credential
                .legacy_user_handle
                .as_ref()
                .map_or_else(|| user_id.as_bytes().as_slice(), <[u8; 32]>::as_slice);
            if response.get_user_unique_id() != Some(expected_handle)
                || credential.backup_eligible != flags.backup_eligible
                || ((credential.sign_count != 0 || flags.counter != 0)
                    && flags.counter <= credential.sign_count)
            {
                return Err(PasskeyError::Unauthorized);
            }
            let changed = credential
                .key
                .update_credential(&verified)
                .ok_or(PasskeyError::Unauthorized)?;
            credential.sign_count = flags.counter;
            Ok(((), changed))
        })?;
        Ok(credential_id)
    }

    /// Resolve a current session by rechecking its durable user and credential.
    pub fn is_authenticated(
        &self,
        token: &str,
        now: DateTime<Utc>,
    ) -> Result<Option<PasskeyUser>, PasskeyError> {
        let mut runtime = self.runtime()?;
        runtime
            .sessions
            .retain(|_, session| now < session.expires_at);
        if !valid_token(token) {
            return Ok(None);
        }
        let key = hash_token(token);
        let Some(session) = runtime.sessions.get(&key) else {
            return Ok(None);
        };
        let state = self.store.read()?;
        let user = state.enabled_user(session.user_id).ok().filter(|user| {
            user.credentials
                .iter()
                .any(|credential| credential.id == session.credential_id && !credential.revoked)
        });
        if user.is_none() {
            runtime.sessions.remove(&key);
        }
        Ok(user.map(User::public))
    }

    pub fn revoke_user(&self, user_id: Uuid) -> Result<(), PasskeyError> {
        let mut runtime = self.runtime()?;
        self.store.change(|state| {
            let user = state
                .users
                .iter_mut()
                .find(|user| user.id == user_id)
                .ok_or(PasskeyError::NotFound)?;
            let changed = user.enabled;
            user.enabled = false;
            let revoked_invitation = invitations::revoke_user(state, user_id);
            Ok(((), changed || revoked_invitation))
        })?;
        runtime
            .pending
            .retain(|_, ceremony| ceremony.user_id != user_id);
        runtime
            .sessions
            .retain(|_, session| session.user_id != user_id);
        runtime
            .devices
            .revoke(|authorization| authorization.user_id == user_id);
        Ok(())
    }

    pub fn revoke_credential(&self, credential_id: &str) -> Result<(), PasskeyError> {
        let mut runtime = self.runtime()?;
        self.store.change(|state| {
            let credential = state
                .users
                .iter_mut()
                .flat_map(|user| &mut user.credentials)
                .find(|credential| credential.id == credential_id)
                .ok_or(PasskeyError::NotFound)?;
            let changed = !credential.revoked;
            credential.revoked = true;
            Ok(((), changed))
        })?;
        runtime
            .sessions
            .retain(|_, session| session.credential_id != credential_id);
        runtime
            .devices
            .revoke(|authorization| authorization.credential_id == credential_id);
        Ok(())
    }

    /// Configured relying-party origin.
    #[must_use]
    pub fn origin(&self) -> &str {
        &self.origin
    }

    /// Invalidate the supplied session if it exists.
    pub fn logout(&self, token: &str) -> Result<(), PasskeyError> {
        if valid_token(token) {
            self.runtime()?.sessions.remove(&hash_token(token));
        }
        Ok(())
    }

    fn runtime(&self) -> Result<MutexGuard<'_, Runtime>, PasskeyError> {
        self.runtime
            .lock()
            .map_err(|_| PasskeyError::StoreUnavailable)
    }
}

fn validate_origin(value: &str) -> Result<Url, PasskeyError> {
    let invalid = PasskeyError::InvalidOrigin;
    let (scheme, authority) = value.split_once("://").ok_or(invalid)?;
    if authority.is_empty()
        || authority.contains(['@', '/', '?', '#', '\\', '%'])
        || value
            .chars()
            .any(|char| char.is_control() || char.is_whitespace())
    {
        return Err(invalid);
    }
    let url = Url::parse(value).map_err(|_| invalid)?;
    let host = url.domain().ok_or(invalid)?;
    if host.len() > 253
        || !host.split('.').all(valid_dns_label)
        || authority.ends_with(':')
        || url.port() == Some(0)
        || !(scheme == "https" || (scheme == "http" && host == "localhost"))
    {
        return Err(invalid);
    }
    Ok(url)
}

fn valid_dns_label(label: &str) -> bool {
    let bytes = label.as_bytes();
    bytes.len() <= 63
        && bytes.first().is_some_and(u8::is_ascii_alphanumeric)
        && bytes.last().is_some_and(u8::is_ascii_alphanumeric)
        && bytes
            .iter()
            .all(|byte| byte.is_ascii_alphanumeric() || *byte == b'-')
}

#[derive(Default)]
struct Runtime {
    pending: HashMap<String, Ceremony>,
    sessions: HashMap<[u8; 32], SessionState>,
    starts: VecDeque<DateTime<Utc>>,
    devices: devices::Devices,
}

struct Ceremony {
    user_id: Uuid,
    expires_at: DateTime<Utc>,
    kind: CeremonyKind,
}

enum CeremonyKind {
    Registration {
        state: PasskeyRegistration,
        invitation: Option<String>,
    },
    Discoverable {
        state: webauthn_rs::prelude::DiscoverableAuthentication,
        device_id: Option<String>,
    },
    Authentication {
        state: PasskeyAuthentication,
        device_id: Option<String>,
    },
}

struct SessionState {
    expires_at: DateTime<Utc>,
    user_id: Uuid,
    credential_id: String,
}

impl Runtime {
    fn admit_start(&mut self, now: DateTime<Utc>) -> Result<(), PasskeyError> {
        self.pending.retain(|_, ceremony| now < ceremony.expires_at);
        if self.pending.len() >= MAX_PENDING {
            return Err(PasskeyError::Capacity);
        }
        admit_start_bucket(&mut self.starts, now)
    }

    fn begin(
        &mut self,
        now: DateTime<Utc>,
        user_id: Uuid,
        kind: CeremonyKind,
    ) -> Result<String, PasskeyError> {
        let expires_at = now
            .checked_add_signed(CEREMONY_TTL)
            .ok_or(PasskeyError::InvalidRequest)?;
        let token = random_token()?;
        if self.pending.contains_key(token.as_str()) {
            return Err(PasskeyError::StoreUnavailable);
        }
        self.pending.insert(
            token.to_string(),
            Ceremony {
                user_id,
                expires_at,
                kind,
            },
        );
        Ok(token.to_string())
    }

    fn take(&mut self, identifier: &str, now: DateTime<Utc>) -> Result<Ceremony, PasskeyError> {
        if identifier.len() != 43 {
            return Err(PasskeyError::Expired);
        }
        self.pending
            .remove(identifier)
            .filter(|ceremony| now < ceremony.expires_at)
            .ok_or(PasskeyError::Expired)
    }

    fn admit_session(&mut self, now: DateTime<Utc>) -> Result<(), PasskeyError> {
        self.sessions.retain(|_, session| now < session.expires_at);
        if self.sessions.len() >= MAX_SESSIONS {
            return Err(PasskeyError::Capacity);
        }
        Ok(())
    }

    fn prepare_session(
        &self,
        now: DateTime<Utc>,
        user_id: Uuid,
        credential_id: String,
    ) -> Result<PasskeySession, PasskeyError> {
        let token = random_token()?;
        if self.sessions.contains_key(&hash_token(&token)) {
            return Err(PasskeyError::StoreUnavailable);
        }
        let expires_at = now
            .checked_add_signed(SESSION_TTL)
            .ok_or(PasskeyError::InvalidRequest)?;
        Ok(PasskeySession {
            token,
            expires_at,
            user_id,
            credential_id,
        })
    }

    fn commit_session(&mut self, session: PasskeySession) -> PasskeySession {
        self.sessions.insert(
            hash_token(&session.token),
            SessionState {
                expires_at: session.expires_at,
                user_id: session.user_id,
                credential_id: session.credential_id.clone(),
            },
        );
        session
    }
}

fn admit_start_bucket(
    starts: &mut VecDeque<DateTime<Utc>>,
    now: DateTime<Utc>,
) -> Result<(), PasskeyError> {
    let window = TimeDelta::seconds(60);
    starts.retain(|started| now - *started < window);
    if starts.len() >= MAX_STARTS_PER_MINUTE {
        return Err(PasskeyError::Capacity);
    }
    starts.push_back(now);
    Ok(())
}

fn random_token() -> Result<Zeroizing<String>, PasskeyError> {
    let mut random = Zeroizing::new([0; 32]);
    SystemRandom::new()
        .fill(&mut *random)
        .map_err(|_| PasskeyError::StoreUnavailable)?;
    let mut token = Zeroizing::new(String::with_capacity(43));
    URL_SAFE_NO_PAD.encode_string(&random[..], &mut token);
    Ok(token)
}

fn valid_token(token: &str) -> bool {
    token.len() == 43
        && URL_SAFE_NO_PAD
            .decode(token)
            .is_ok_and(|bytes| bytes.len() == 32)
}

fn hash_token(token: &str) -> [u8; 32] {
    let mut value = [0; 32];
    value.copy_from_slice(digest(&SHA256, token.as_bytes()).as_ref());
    value
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn session_limit_does_not_evict_active_sessions_and_expires_at_boundary() {
        let now = DateTime::from_timestamp(1_800_000_000, 0).unwrap();
        let expiry = now + SESSION_TTL;
        let mut runtime = Runtime::default();
        for i in 0..MAX_SESSIONS {
            let mut id = [0; 32];
            id[..8].copy_from_slice(&(i as u64).to_be_bytes());
            runtime.sessions.insert(
                id,
                SessionState {
                    expires_at: expiry,
                    user_id: Uuid::nil(),
                    credential_id: "fixture".into(),
                },
            );
        }
        assert_eq!(runtime.admit_session(now), Err(PasskeyError::Capacity));
        assert_eq!(runtime.sessions.len(), MAX_SESSIONS);
        assert_eq!(runtime.admit_session(expiry), Ok(()));
        assert!(runtime.sessions.is_empty());
    }
}
