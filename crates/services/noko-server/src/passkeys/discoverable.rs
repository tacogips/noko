//! Verified discoverable authentication without a preselected user.

use chrono::{DateTime, Utc};
use uuid::Uuid;
use webauthn_rs::prelude::Credential;

use super::{
    CeremonyKind, PasskeyChallenge, PasskeyError, PasskeyService, PasskeySession,
    PublicKeyCredential, RequestChallengeResponse, wire,
};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};

/// Browser login returns a session; device authorization returns no bearer token.
pub enum DiscoverableResult {
    Browser(PasskeySession),
    DeviceAuthorized,
}

impl PasskeyService {
    /// Start a user-discoverable login, optionally bound to a pending device.
    pub fn begin_discoverable_authentication(
        &self,
        device_id: Option<&str>,
        now: DateTime<Utc>,
    ) -> Result<PasskeyChallenge<RequestChallengeResponse>, PasskeyError> {
        let mut runtime = self.runtime()?;
        if let Some(id) = device_id {
            runtime.devices.check_unapproved(id, now)?;
        }
        runtime.admit_start(now)?;
        let (response, state) = self
            .webauthn
            .start_discoverable_authentication()
            .map_err(|_| PasskeyError::Unauthorized)?;
        let ceremony_id = runtime.begin(
            now,
            Uuid::nil(),
            CeremonyKind::Discoverable {
                state,
                device_id: device_id.map(str::to_owned),
            },
        )?;
        Ok(PasskeyChallenge {
            ceremony_id,
            response,
        })
    }

    /// Consume the ceremony and verify against the exact durable credential and handle.
    pub fn finish_discoverable_authentication(
        &self,
        ceremony_id: &str,
        response: &PublicKeyCredential,
        now: DateTime<Utc>,
    ) -> Result<DiscoverableResult, PasskeyError> {
        let mut runtime = self.runtime()?;
        let pending = runtime.take(ceremony_id, now)?;
        let CeremonyKind::Discoverable {
            state: authentication,
            device_id,
        } = pending.kind
        else {
            return Err(PasskeyError::InvalidRequest);
        };
        if let Some(id) = &device_id {
            runtime.devices.check_unapproved(id, now)?;
        } else {
            runtime.admit_session(now)?;
        }
        let flags = wire::assertion(response, &self.origin)?;
        let credential_id = URL_SAFE_NO_PAD.encode(&response.raw_id);
        let (user_id, session) = self.store.change(|state| {
            let user = state
                .users
                .iter_mut()
                .find(|user| {
                    user.enabled
                        && user
                            .credentials
                            .iter()
                            .any(|key| !key.revoked && key.id == credential_id)
                })
                .ok_or(PasskeyError::Unauthorized)?;
            let key = user
                .credentials
                .iter_mut()
                .find(|key| !key.revoked && key.id == credential_id)
                .ok_or(PasskeyError::Unauthorized)?;
            let expected_handle = key
                .legacy_user_handle
                .as_ref()
                .map_or_else(|| user.id.as_bytes().as_slice(), <[u8; 32]>::as_slice);
            if response.get_user_unique_id() != Some(expected_handle) {
                return Err(PasskeyError::Unauthorized);
            }
            let credential: Credential = key.key.clone().into();
            let verified = self
                .webauthn
                .finish_discoverable_authentication_v2(response, authentication, &credential)
                .map_err(|_| PasskeyError::Unauthorized)?;
            if !verified.user_verified()
                || verified.cred_id().as_slice() != response.raw_id
                || verified.counter() != flags.counter
                || verified.backup_eligible() != flags.backup_eligible
                || key.backup_eligible != flags.backup_eligible
                || ((key.sign_count != 0 || flags.counter != 0) && flags.counter <= key.sign_count)
            {
                return Err(PasskeyError::Unauthorized);
            }
            let session = if device_id.is_none() {
                Some(runtime.prepare_session(now, user.id, credential_id.clone())?)
            } else {
                None
            };
            let changed = key
                .key
                .update_credential(&verified)
                .ok_or(PasskeyError::Unauthorized)?;
            key.sign_count = flags.counter;
            Ok(((user.id, session), changed))
        })?;
        if let Some(id) = device_id {
            runtime
                .devices
                .authorize_discoverable(&id, now, user_id, credential_id)?;
            Ok(DiscoverableResult::DeviceAuthorized)
        } else {
            let session = session.ok_or(PasskeyError::StoreUnavailable)?;
            Ok(DiscoverableResult::Browser(runtime.commit_session(session)))
        }
    }
}
