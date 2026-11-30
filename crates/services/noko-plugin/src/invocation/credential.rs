use std::fmt;

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use ring::{
    digest,
    rand::{SecureRandom, SystemRandom},
};
use zeroize::Zeroizing;

use super::{InvocationError, InvocationId};

/// The HTTP dispatcher must claim every bearer starting with this prefix.
pub const PLUGIN_BEARER_PREFIX: &str = "noko_plg_";
const BODY_BYTES: usize = 43;
const RANDOM_BYTES: usize = 32;

/// A 256-bit bearer credential held in zeroizing storage.
pub struct PluginBearerToken(Zeroizing<String>);

impl PluginBearerToken {
    /// Explicitly expose the bearer for injection into its confined subprocess.
    pub fn expose_secret(&self) -> &str {
        self.0.as_str()
    }
}

impl fmt::Debug for PluginBearerToken {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("PluginBearerToken([REDACTED])")
    }
}

pub(super) struct TokenDigest(pub(super) [u8; 32]);

impl TokenDigest {
    pub(super) fn new(bearer: &str) -> Self {
        let mut value = [0; 32];
        value.copy_from_slice(digest::digest(&digest::SHA256, bearer.as_bytes()).as_ref());
        Self(value)
    }

    pub(super) fn from_bearer(bearer: &str) -> Option<Self> {
        let body = bearer.strip_prefix(PLUGIN_BEARER_PREFIX)?;
        if body.len() != BODY_BYTES {
            return None;
        }
        let mut decoded = Zeroizing::new([0; RANDOM_BYTES + 1]);
        if URL_SAFE_NO_PAD.decode_slice(body, &mut decoded[..]).ok()? != RANDOM_BYTES {
            return None;
        }
        Some(Self::new(bearer))
    }
}

pub(super) fn mint() -> Result<(InvocationId, PluginBearerToken), InvocationError> {
    let mut randomness = Zeroizing::new([0; RANDOM_BYTES]);
    let mut id_bits = [0; 16];
    let random = SystemRandom::new();
    random
        .fill(&mut *randomness)
        .map_err(|_| InvocationError::Unavailable)?;
    random
        .fill(&mut id_bits)
        .map_err(|_| InvocationError::Unavailable)?;
    let invocation_id = InvocationId(uuid::Builder::from_random_bytes(id_bits).into_uuid());

    let mut token = Zeroizing::new(String::with_capacity(
        PLUGIN_BEARER_PREFIX.len() + BODY_BYTES,
    ));
    token.push_str(PLUGIN_BEARER_PREFIX);
    URL_SAFE_NO_PAD.encode_string(&randomness[..], &mut token);
    Ok((invocation_id, PluginBearerToken(token)))
}
