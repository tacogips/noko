//! Preliminary host binding for a commit grant. This is not execution authority.
use std::{
    path::{Component, Path, PathBuf},
    time::Duration,
};

/// Host-authenticated binding to be checked before provisioning Git custody.
///
/// This value does not admit a repository, protect configuration, reserve a store,
/// or establish exclusive ownership. It cannot authorize a Git operation by itself.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommitGrantCandidate {
    owner: String,
    origin: String,
    workflow: String,
    repository: PathBuf,
    common_dir: PathBuf,
    verified_noreply: Option<String>,
    max_files: usize,
    max_message_bytes: usize,
    timeout: Duration,
}

/// Invalid or unauthorized host binding.
#[derive(Debug, thiserror::Error)]
#[error("invalid or unauthorized commit grant candidate")]
pub struct GrantCandidateError;

impl CommitGrantCandidate {
    /// Construct a candidate from trusted host data. `verify_identity` must check
    /// the exact address against the authenticated owner's verified account; a
    /// syntactically valid address alone is insufficient.
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        owner: String,
        origin: String,
        workflow: String,
        repository: PathBuf,
        common_dir: PathBuf,
        noreply: Option<String>,
        max_files: usize,
        max_message_bytes: usize,
        timeout: Duration,
        verify_identity: impl FnOnce(&str, &str) -> bool,
    ) -> Result<Self, GrantCandidateError> {
        let valid_id =
            |s: &str| !s.is_empty() && s.len() <= 1024 && !s.chars().any(char::is_control);
        let valid_path = |p: &Path| {
            p.is_absolute()
                && p.components()
                    .all(|c| matches!(c, Component::RootDir | Component::Normal(_)))
        };
        if !valid_id(&owner)
            || !valid_id(&origin)
            || !valid_id(&workflow)
            || !valid_path(&repository)
            || !valid_path(&common_dir)
            || max_files == 0
            || max_files > 2048
            || max_message_bytes == 0
            || max_message_bytes > 4096
            || timeout.is_zero()
            || timeout > Duration::from_secs(300)
        {
            return Err(GrantCandidateError);
        }
        if let Some(email) = &noreply {
            let local = email
                .strip_suffix("@users.noreply.github.com")
                .ok_or(GrantCandidateError)?;
            if email.len() > 254
                || local.is_empty()
                || !local
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'_' | b'.'))
                || !verify_identity(&owner, email)
            {
                return Err(GrantCandidateError);
            }
        }
        Ok(Self {
            owner,
            origin,
            workflow,
            repository,
            common_dir,
            verified_noreply: noreply,
            max_files,
            max_message_bytes,
            timeout,
        })
    }

    /// Bounds selected by the trusted host for this candidate.
    #[must_use]
    pub fn limits(&self) -> (usize, usize, Duration) {
        (self.max_files, self.max_message_bytes, self.timeout)
    }

    /// Bind all candidate authority and bounds to an authored capability digest.
    pub fn bind_capability_digest(&self, base: &str) -> Result<String, GrantCandidateError> {
        if base.len() != 64
            || !base
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(GrantCandidateError);
        }
        let repository = self.repository.to_str().ok_or(GrantCandidateError)?;
        let common_dir = self.common_dir.to_str().ok_or(GrantCandidateError)?;
        let mut value = serde_json::json!({
            "domain": "noko/git-commit-host-grant-v1", "base": base,
            "owner": self.owner, "origin": self.origin, "workflow": self.workflow,
            "repository": repository, "common_dir": common_dir,
            "verified_noreply": self.verified_noreply, "max_files": self.max_files,
            "max_message_bytes": self.max_message_bytes,
            "timeout_nanos": self.timeout.as_nanos().to_string(),
        });
        value.sort_all_objects();
        let bytes = serde_json::to_vec(&value).map_err(|_| GrantCandidateError)?;
        Ok(crate::commit::digest(&bytes))
    }

    /// Bind a host-supplied display name and UTC timestamp to the verified email.
    /// This value is still only a candidate, not repository execution authority.
    pub fn identity(
        &self,
        name: &str,
        unix_seconds: u64,
    ) -> Result<crate::HostCommitIdentity, GrantCandidateError> {
        crate::HostCommitIdentity::new(name, self.verified_noreply.as_deref(), unix_seconds)
    }

    /// Check the full authenticated host binding, before repository admission.
    pub fn matches(
        &self,
        owner: &str,
        origin: &str,
        workflow: &str,
        repository: &Path,
        common_dir: &Path,
    ) -> bool {
        self.owner == owner
            && self.origin == origin
            && self.workflow == workflow
            && self.repository == repository
            && self.common_dir == common_dir
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn candidate(
        email: Option<&str>,
        verified: bool,
    ) -> Result<CommitGrantCandidate, GrantCandidateError> {
        CommitGrantCandidate::new(
            "owner".into(),
            "origin".into(),
            "workflow".into(),
            "/fixture/repo".into(),
            "/fixture/common".into(),
            email.map(str::to_owned),
            2048,
            4096,
            Duration::from_secs(30),
            |owner, _| owner == "owner" && verified,
        )
    }
    #[test]
    fn matches_all_binding_components() {
        let c = candidate(Some("42+test@users.noreply.github.com"), true).unwrap();
        let matches = |o, r, w, p, g| c.matches(o, r, w, Path::new(p), Path::new(g));
        assert!(matches(
            "owner",
            "origin",
            "workflow",
            "/fixture/repo",
            "/fixture/common"
        ));
        assert!(!matches(
            "other",
            "origin",
            "workflow",
            "/fixture/repo",
            "/fixture/common"
        ));
        assert!(!matches(
            "owner",
            "other",
            "workflow",
            "/fixture/repo",
            "/fixture/common"
        ));
        assert!(!matches(
            "owner",
            "origin",
            "other",
            "/fixture/repo",
            "/fixture/common"
        ));
        assert!(!matches(
            "owner",
            "origin",
            "workflow",
            "/fixture/other",
            "/fixture/common"
        ));
        assert!(!matches(
            "owner",
            "origin",
            "workflow",
            "/fixture/repo",
            "/fixture/other"
        ));
    }
    #[test]
    fn capability_binds_authority_and_limits() {
        let first = candidate(None, false).unwrap();
        let changed = CommitGrantCandidate::new(
            "owner".into(),
            "origin".into(),
            "workflow".into(),
            "/fixture/repo".into(),
            "/fixture/common".into(),
            None,
            3,
            4096,
            Duration::from_secs(30),
            |_, _| false,
        )
        .unwrap();
        let base = "a".repeat(64);
        assert_eq!(first.limits(), (2048, 4096, Duration::from_secs(30)));
        assert_eq!(
            first.bind_capability_digest(&base).unwrap(),
            "c144c89b4564f38d9312a6f78bf4b8f2eb5722cb5eba8eb8fdd67a438c1bd619"
        );
        assert_ne!(
            first.bind_capability_digest(&base).unwrap(),
            changed.bind_capability_digest(&base).unwrap()
        );
        assert_ne!(
            first.bind_capability_digest(&base).unwrap(),
            first.bind_capability_digest(&"b".repeat(64)).unwrap()
        );
        assert!(first.bind_capability_digest("invalid").is_err());
    }

    #[test]
    fn identity_requires_syntax_and_host_verification() {
        assert!(candidate(None, false).is_ok());
        assert!(candidate(Some("test@users.noreply.github.com"), false).is_err());
        assert!(candidate(Some("test@example.invalid"), true).is_err());
        assert!(candidate(Some("@users.noreply.github.com"), true).is_err());
    }
    #[test]
    fn identity_bounds_and_digest_bind_exact_values() {
        let candidate = candidate(Some("42+test@users.noreply.github.com"), true).unwrap();
        for name in ["", " ", " name", "name ", "a<b", "a>b", "a\nb", "a\0b"] {
            assert!(candidate.identity(name, 1_700_000_000).is_err());
        }
        assert!(candidate.identity(&"x".repeat(257), 1).is_err());
        assert!(candidate.identity("Name", 0).is_err());
        assert!(candidate.identity("Name", 253_402_300_800).is_err());
        let a = candidate.identity("Name", 1_700_000_000).unwrap();
        let b = candidate.identity("Other", 1_700_000_000).unwrap();
        let c = candidate.identity("Name", 1_700_000_001).unwrap();
        let base = "a".repeat(64);
        assert_ne!(
            a.bind_capability_digest(&base).unwrap(),
            b.bind_capability_digest(&base).unwrap()
        );
        assert_ne!(
            a.bind_capability_digest(&base).unwrap(),
            c.bind_capability_digest(&base).unwrap()
        );
        assert!(a.bind_capability_digest("invalid").is_err());
        let empty = super::tests::candidate(None, false)
            .unwrap()
            .identity("Name", 1_700_000_000)
            .unwrap();
        assert_ne!(
            a.bind_capability_digest(&base).unwrap(),
            empty.bind_capability_digest(&base).unwrap()
        );
        assert!(
            empty
                .environment()
                .iter()
                .filter(|(k, _)| k.ends_with("_EMAIL"))
                .all(|(_, v)| v.is_empty())
        );
    }
}
