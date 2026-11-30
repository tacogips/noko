//! Device authorization with separate admission and a one-use secret exchange.

use std::collections::{HashMap, VecDeque};

use chrono::{DateTime, TimeDelta, Utc};
use subtle::ConstantTimeEq;
use uuid::Uuid;
use zeroize::Zeroizing;

use super::{
    CeremonyKind, PasskeyChallenge, PasskeyError, PasskeyService, PasskeySession,
    PublicKeyCredential, RequestChallengeResponse, admit_start_bucket, hash_token, random_token,
    valid_token,
};

const DEVICE_TTL: TimeDelta = TimeDelta::seconds(300);
const MAX_DEVICES: usize = 256;

/// One-time start response for a device authorization request.
pub struct DeviceStart {
    pub id: String,
    pub secret: Zeroizing<String>,
    pub code: String,
    pub verification_url: String,
    pub expires_at: DateTime<Utc>,
}

/// Browser-facing identity confirmation for a pending device.
pub struct DeviceInfo {
    pub code: String,
    pub origin: String,
}

pub enum DevicePoll {
    Pending,
    Authorized(PasskeySession),
}

#[derive(Default)]
pub(super) struct Devices {
    pending: HashMap<String, Device>,
    starts: VecDeque<DateTime<Utc>>,
}

struct Device {
    secret: [u8; 32],
    code: String,
    expires_at: DateTime<Utc>,
    authorized: Option<Authorization>,
}

pub(super) struct Authorization {
    pub(super) user_id: Uuid,
    pub(super) credential_id: String,
}

impl PasskeyService {
    /// Allocate a pending device within its own rate and capacity budget.
    pub fn start_device(&self, now: DateTime<Utc>) -> Result<DeviceStart, PasskeyError> {
        let mut runtime = self.runtime()?;
        let devices = &mut runtime.devices;
        devices.pending.retain(|_, device| now < device.expires_at);
        if devices.pending.len() >= MAX_DEVICES {
            return Err(PasskeyError::Capacity);
        }
        admit_start_bucket(&mut devices.starts, now)?;
        let id = random_token()?.to_string();
        if devices.pending.contains_key(&id) {
            return Err(PasskeyError::StoreUnavailable);
        }
        let secret = random_token()?;
        let code = random_token()?[..8].to_ascii_uppercase();
        let expires_at = now
            .checked_add_signed(DEVICE_TTL)
            .ok_or(PasskeyError::InvalidRequest)?;
        let verification_url = format!("{}/#/auth/device/{id}", self.origin);
        devices.pending.insert(
            id.clone(),
            Device {
                secret: hash_token(&secret),
                code: code.clone(),
                expires_at,
                authorized: None,
            },
        );
        Ok(DeviceStart {
            id,
            secret,
            code,
            verification_url,
            expires_at,
        })
    }

    pub fn device_info(&self, id: &str, now: DateTime<Utc>) -> Result<DeviceInfo, PasskeyError> {
        let runtime = self.runtime()?;
        let device = runtime.devices.unapproved(id, now)?;
        Ok(DeviceInfo {
            code: device.code.clone(),
            origin: self.origin.clone(),
        })
    }

    /// Start browser verification for an existing user and pending device.
    pub fn begin_device_authentication(
        &self,
        id: &str,
        user_id: Uuid,
        now: DateTime<Utc>,
    ) -> Result<PasskeyChallenge<RequestChallengeResponse>, PasskeyError> {
        let mut runtime = self.runtime()?;
        runtime.devices.unapproved(id, now)?;
        self.start_authentication(&mut runtime, user_id, now, Some(id.to_owned()))
    }

    /// Verify a signed device-bound challenge without giving the browser a session token.
    pub fn finish_device_authentication(
        &self,
        ceremony_id: &str,
        response: &PublicKeyCredential,
        now: DateTime<Utc>,
    ) -> Result<(), PasskeyError> {
        let mut runtime = self.runtime()?;
        let pending = runtime.take(ceremony_id, now)?;
        let CeremonyKind::Authentication {
            state,
            device_id: Some(id),
        } = pending.kind
        else {
            return Err(PasskeyError::InvalidRequest);
        };
        runtime.devices.unapproved(&id, now)?;
        let credential_id = self.verify_assertion(pending.user_id, &state, response)?;
        let device = runtime
            .devices
            .pending
            .get_mut(&id)
            .ok_or(PasskeyError::Expired)?;
        device.authorized = Some(Authorization {
            user_id: pending.user_id,
            credential_id,
        });
        Ok(())
    }

    /// Poll with the device secret and consume successful authorization exactly once.
    pub fn poll_device(
        &self,
        id: &str,
        secret: &str,
        now: DateTime<Utc>,
    ) -> Result<DevicePoll, PasskeyError> {
        let mut runtime = self.runtime()?;
        let device = runtime.devices.with_secret(id, secret, now)?;
        let Some(authorization) = &device.authorized else {
            return Ok(DevicePoll::Pending);
        };
        let state = self.store.read()?;
        if !state.enabled_user(authorization.user_id).is_ok_and(|user| {
            user.credentials
                .iter()
                .any(|key| key.id == authorization.credential_id && !key.revoked)
        }) {
            runtime.devices.pending.remove(id);
            return Err(PasskeyError::Unauthorized);
        }
        let user_id = authorization.user_id;
        let credential_id = authorization.credential_id.clone();
        runtime.admit_session(now)?;
        let session = runtime.prepare_session(now, user_id, credential_id)?;
        runtime.devices.pending.remove(id);
        Ok(DevicePoll::Authorized(runtime.commit_session(session)))
    }

    /// Cancel only the device that owns the presented secret.
    pub fn cancel_device(
        &self,
        id: &str,
        secret: &str,
        now: DateTime<Utc>,
    ) -> Result<(), PasskeyError> {
        let mut runtime = self.runtime()?;
        runtime.devices.with_secret(id, secret, now)?;
        runtime.devices.pending.remove(id);
        Ok(())
    }
}

impl Devices {
    pub(super) fn authorize_discoverable(
        &mut self,
        id: &str,
        now: DateTime<Utc>,
        user_id: Uuid,
        credential_id: String,
    ) -> Result<(), PasskeyError> {
        self.unapproved(id, now)?;
        let device = self.pending.get_mut(id).ok_or(PasskeyError::Expired)?;
        device.authorized = Some(Authorization {
            user_id,
            credential_id,
        });
        Ok(())
    }

    pub(super) fn check_unapproved(
        &self,
        id: &str,
        now: DateTime<Utc>,
    ) -> Result<(), PasskeyError> {
        self.unapproved(id, now).map(|_| ())
    }
    fn unapproved(&self, id: &str, now: DateTime<Utc>) -> Result<&Device, PasskeyError> {
        self.pending
            .get(id)
            .filter(|device| now < device.expires_at && device.authorized.is_none())
            .ok_or(PasskeyError::Expired)
    }

    fn with_secret(
        &self,
        id: &str,
        secret: &str,
        now: DateTime<Utc>,
    ) -> Result<&Device, PasskeyError> {
        if !valid_token(secret) {
            return Err(PasskeyError::Expired);
        }
        let digest = hash_token(secret);
        self.pending
            .get(id)
            .filter(|device| bool::from(device.secret.ct_eq(&digest)) && now < device.expires_at)
            .ok_or(PasskeyError::Expired)
    }

    pub(super) fn revoke(&mut self, invalid: impl Fn(&Authorization) -> bool) {
        self.pending.retain(|_, device| {
            device
                .authorized
                .as_ref()
                .is_none_or(|authorization| !invalid(authorization))
        });
    }
}
