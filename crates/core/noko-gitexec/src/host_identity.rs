//! Exact identity supplied by an authenticated host grant candidate.
use crate::{CommitError, GrantCandidateError, commit};

/// A bounded display name, verified or empty address, and exact UTC timestamp.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostCommitIdentity {
    name: String,
    email: String,
    unix_seconds: u64,
}

impl HostCommitIdentity {
    /// The identity a repository's own configuration declares. The caller must
    /// pass the values of that repository's `user.name` and `user.email`
    /// unchanged; a missing or empty value is an error, never a default.
    pub fn from_repository_config(
        name: &str,
        email: &str,
        unix_seconds: u64,
    ) -> Result<Self, GrantCandidateError> {
        if email.is_empty()
            || email.len() > 254
            || email
                .chars()
                .any(|c| c.is_control() || c.is_whitespace() || matches!(c, '<' | '>'))
        {
            return Err(GrantCandidateError);
        }
        Self::new(name, Some(email), unix_seconds)
    }

    pub(crate) fn new(
        name: &str,
        email: Option<&str>,
        unix_seconds: u64,
    ) -> Result<Self, GrantCandidateError> {
        if name.is_empty()
            || name.len() > 256
            || name.trim() != name
            || name.starts_with(['.', ',', ':', ';', '"', '\\', '\''])
            || name.ends_with(['.', ',', ':', ';', '"', '\\', '\''])
            || name
                .chars()
                .any(|c| c.is_control() || matches!(c, '<' | '>'))
            || !(1..=253_402_300_799).contains(&unix_seconds)
        {
            return Err(GrantCandidateError);
        }
        Ok(Self {
            name: name.into(),
            email: email.unwrap_or("").into(),
            unix_seconds,
        })
    }

    /// Derive the capability binding used for journal validation and replay.
    /// The base must digest the remaining effective capability, independently of this identity.
    pub fn bind_capability_digest(&self, base: &str) -> Result<String, CommitError> {
        if base.len() != 64
            || !base
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(CommitError::InvalidInput);
        }
        let mut value = serde_json::json!({"domain": "noko/git-commit-host-identity-v1", "base": base,
            "name": self.name, "email": self.email, "unix_seconds": self.unix_seconds});
        value.sort_all_objects();
        Ok(commit::digest(&serde_json::to_vec(&value)?))
    }

    pub(crate) fn environment(&self) -> Vec<(String, String)> {
        let date = format!("@{} +0000", self.unix_seconds);
        ["AUTHOR", "COMMITTER"]
            .into_iter()
            .flat_map(|role| {
                [
                    (format!("GIT_{role}_NAME"), self.name.clone()),
                    (format!("GIT_{role}_EMAIL"), self.email.clone()),
                    (format!("GIT_{role}_DATE"), date.clone()),
                ]
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identity_matches_feature_off_digest() {
        let identity = HostCommitIdentity::new("Alice", None, 1).unwrap();
        assert_eq!(
            identity.bind_capability_digest(&"0".repeat(64)).unwrap(),
            "028c0592a64d37a888ca3c1144ce48604dea020cf9aabcd5eb5417688d6e9d6b"
        );
    }
}
