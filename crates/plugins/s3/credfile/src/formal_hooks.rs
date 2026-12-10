//! Feature-gated access to production credential validation.

use zeroize::Zeroizing;

/// Check an entry using the same validator as credential file loading.
pub fn valid_entry(access_key_id: &str, secret_access_key: &str) -> bool {
    super::valid_entry(&super::Entry {
        access_key_id: access_key_id.to_owned(),
        secret_access_key: super::SecretString(Zeroizing::new(secret_access_key.to_owned())),
        principal_id: None,
    })
}
