//! Durable single-use enrollment invitations.

use std::collections::BTreeMap;

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use chrono::{DateTime, TimeDelta, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;
use zeroize::Zeroizing;

use super::{
    CeremonyKind, CreationChallengeResponse, PasskeyChallenge, PasskeyError, PasskeyService,
    hash_token, random_token,
    storage::{self, State, User},
};

const INVITE_TTL: TimeDelta = TimeDelta::seconds(900);
const MAX_INVITATIONS: usize = 256;

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Invitation {
    user_id: Uuid,
    expires_at: DateTime<Utc>,
}

/// Enrollment invitation delivered only at issuance.
pub struct IssuedInvitation {
    pub token: Zeroizing<String>,
    pub expires_at: DateTime<Utc>,
    pub user_id: Uuid,
}

impl PasskeyService {
    /// Issue an invitation and provision its enabled user in one durable commit.
    pub fn issue_invitation(
        &self,
        name: &str,
        now: DateTime<Utc>,
    ) -> Result<IssuedInvitation, PasskeyError> {
        let name = name.trim();
        if !storage::valid_name(name) {
            return Err(PasskeyError::InvalidRequest);
        }
        let token = random_token()?;
        let expires_at = now
            .checked_add_signed(INVITE_TTL)
            .ok_or(PasskeyError::InvalidRequest)?;
        let digest = invitation_digest(&token).ok_or(PasskeyError::StoreUnavailable)?;
        let user_id = self.store.change(|state| {
            state
                .invitations
                .retain(|_, invite| now < invite.expires_at);
            if state.invitations.len() >= MAX_INVITATIONS {
                return Err(PasskeyError::Capacity);
            }
            if state.invitations.contains_key(&digest) {
                return Err(PasskeyError::StoreUnavailable);
            }
            let user_id = state.provision(name)?.id;
            state.invitations.insert(
                digest,
                Invitation {
                    user_id,
                    expires_at,
                },
            );
            Ok((user_id, true))
        })?;
        Ok(IssuedInvitation {
            token,
            expires_at,
            user_id,
        })
    }

    /// Start the normal verified enrollment path using an unexpired invitation.
    pub fn begin_invited_registration(
        &self,
        token: &str,
        now: DateTime<Utc>,
    ) -> Result<PasskeyChallenge<CreationChallengeResponse>, PasskeyError> {
        let mut runtime = self.runtime()?;
        runtime.admit_start(now)?;
        let digest = invitation_digest(token).ok_or(PasskeyError::Expired)?;
        let state = self.store.read()?;
        let user = invited_user(&state, &digest, now)?;
        let (response, registration) = self.registration_challenge(user)?;
        let ceremony_id = runtime.begin(
            now,
            user.id,
            CeremonyKind::Registration {
                state: registration,
                invitation: Some(digest),
            },
        )?;
        Ok(PasskeyChallenge {
            ceremony_id,
            response,
        })
    }
}

pub(super) fn consume(
    state: &mut State,
    digest: &str,
    user_id: Uuid,
    now: DateTime<Utc>,
) -> Result<(), PasskeyError> {
    if invited_user(state, digest, now)?.id != user_id {
        return Err(PasskeyError::Expired);
    }
    state.invitations.remove(digest);
    Ok(())
}

pub(super) fn revoke_user(state: &mut State, user_id: Uuid) -> bool {
    let previous = state.invitations.len();
    state
        .invitations
        .retain(|_, invite| invite.user_id != user_id);
    previous != state.invitations.len()
}

pub(super) fn validate(
    invites: &BTreeMap<String, Invitation>,
    users: &[User],
) -> Result<(), PasskeyError> {
    if invites.len() > MAX_INVITATIONS
        || invites.iter().any(|(digest, invite)| {
            digest.len() != 43
                || URL_SAFE_NO_PAD
                    .decode(digest)
                    .map_or(true, |value| value.len() != 32)
                || !users
                    .iter()
                    .any(|user| user.id == invite.user_id && user.enabled)
        })
    {
        return Err(PasskeyError::StoreUnavailable);
    }
    Ok(())
}

fn invitation_digest(token: &str) -> Option<String> {
    super::valid_token(token).then(|| URL_SAFE_NO_PAD.encode(hash_token(token)))
}

fn invited_user<'a>(
    state: &'a State,
    digest: &str,
    now: DateTime<Utc>,
) -> Result<&'a User, PasskeyError> {
    let invite = state
        .invitations
        .get(digest)
        .filter(|invite| now < invite.expires_at)
        .ok_or(PasskeyError::Expired)?;
    state
        .enabled_user(invite.user_id)
        .map_err(|_| PasskeyError::Expired)
}
