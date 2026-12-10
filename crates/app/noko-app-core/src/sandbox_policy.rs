//! Host-side binary policy for sandboxed plugin execution.

use serde::{Deserialize, Serialize};
use std::path::Path;

use noko_flock::{LockFile, LockMode};
use noko_fsafe::{FsafeError, Root};

/// Plugin permission tier, ordered from least to most privileged.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub enum PluginBinaryTier {
    Read,
    Write,
    Admin,
}

/// A binary restriction; absent allowlists and tier limits impose no restriction.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SandboxPluginBinaryPolicy {
    pub allowed_executables: Option<Vec<String>>,
    pub denied_executables: Vec<String>,
    pub max_tier: Option<PluginBinaryTier>,
}

impl SandboxPluginBinaryPolicy {
    /// Check an executable against this policy, with explicit denial taking precedence.
    #[must_use]
    pub fn permits(&self, executable: &str, tier: PluginBinaryTier) -> bool {
        !self
            .denied_executables
            .iter()
            .any(|name| name == executable)
            && self
                .allowed_executables
                .as_ref()
                .is_none_or(|allowed| allowed.iter().any(|name| name == executable))
            && self.max_tier.is_none_or(|maximum| tier <= maximum)
    }

    /// Restrict this policy by another policy without widening either one.
    #[must_use]
    pub fn intersect(&self, other: &Self) -> Self {
        let allowed_executables = match (&self.allowed_executables, &other.allowed_executables) {
            (Some(left), Some(right)) => Some(
                left.iter()
                    .filter(|name| right.contains(name))
                    .cloned()
                    .collect(),
            ),
            (Some(allowed), None) | (None, Some(allowed)) => Some(allowed.clone()),
            (None, None) => None,
        };
        let mut denied_executables = self.denied_executables.clone();
        for name in &other.denied_executables {
            if !denied_executables.contains(name) {
                denied_executables.push(name.clone());
            }
        }
        let max_tier = match (self.max_tier, other.max_tier) {
            (Some(left), Some(right)) => Some(left.min(right)),
            (Some(tier), None) | (None, Some(tier)) => Some(tier),
            (None, None) => None,
        };
        Self {
            allowed_executables,
            denied_executables,
            max_tier,
        }
    }
}

/// Host-owned trust limit and durable, monotonically narrowing binary ceiling.
pub struct PluginPolicyAuthority {
    root: Root,
    trust_tier: PluginBinaryTier,
}

/// An admission held across the process handoff, preventing concurrent ceiling updates.
pub struct PluginPolicyPermit {
    _lock: LockFile,
}

impl PluginPolicyAuthority {
    /// Open an existing host-private directory containing policy state.
    pub fn open(root: &Path, trust_tier: PluginBinaryTier) -> Result<Self, String> {
        let root = Root::open(root, false, None).map_err(|e| e.to_string())?;
        Ok(Self { root, trust_tier })
    }

    fn lock(&self) -> Result<LockFile, String> {
        let (file, _) = self
            .root
            .open_lock_file("plugin-policy.lock", 0o600)
            .map_err(|e| e.to_string())?;
        let lock = LockFile::from_file(file);
        lock.lock(LockMode::Exclusive).map_err(|e| e.to_string())?;
        Ok(lock)
    }

    fn read_locked(&self) -> Result<SandboxPluginBinaryPolicy, String> {
        match self.root.read_file("plugin-policy.json", 1024 * 1024) {
            Ok(bytes) => serde_json::from_slice(&bytes).map_err(|e| e.to_string()),
            Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
                Ok(SandboxPluginBinaryPolicy::default())
            }
            Err(error) => Err(error.to_string()),
        }
    }

    /// Read the current ceiling under the same lock used by updates.
    pub fn ceiling(&self) -> Result<SandboxPluginBinaryPolicy, String> {
        let _lock = self.lock()?;
        self.read_locked()
    }

    /// Persist a requested ceiling only if it does not widen the current one.
    pub fn narrow(
        &self,
        requested: &SandboxPluginBinaryPolicy,
    ) -> Result<SandboxPluginBinaryPolicy, String> {
        let _lock = self.lock()?;
        let current = self.read_locked()?;
        let allowed_narrows = match (&current.allowed_executables, &requested.allowed_executables) {
            (Some(old), Some(new)) => new.iter().all(|name| old.contains(name)),
            (Some(_), None) => false,
            (None, _) => true,
        };
        let denied_narrows = current
            .denied_executables
            .iter()
            .all(|name| requested.denied_executables.contains(name));
        let tier_narrows = match (current.max_tier, requested.max_tier) {
            (Some(old), Some(new)) => new <= old,
            (Some(_), None) => false,
            (None, _) => true,
        };
        if !allowed_narrows || !denied_narrows || !tier_narrows {
            return Err("sandbox ceiling cannot be widened".into());
        }
        let effective = current.intersect(requested);
        let bytes = serde_json::to_vec(&effective).map_err(|e| e.to_string())?;
        self.root
            .write_atomic("plugin-policy.json", &bytes, 0o600)
            .map_err(|e| e.to_string())?;
        Ok(effective)
    }

    /// Reject execution exceeding either the host trust tier or persisted ceiling.
    pub fn authorize(&self, executable: &str, tier: PluginBinaryTier) -> Result<(), String> {
        self.authorize_handoff(executable, tier).map(drop)
    }

    /// Authorize a launch and retain the policy lock until its process handoff is complete.
    ///
    /// The caller must retain the returned permit through the actual spawn, rather than
    /// checking the policy and releasing the lock before launching the process.
    pub fn authorize_handoff(
        &self,
        executable: &str,
        tier: PluginBinaryTier,
    ) -> Result<PluginPolicyPermit, String> {
        if tier > self.trust_tier {
            return Err("plugin execution exceeds host trust tier".into());
        }
        let lock = self.lock()?;
        if !self.read_locked()?.permits(executable, tier) {
            return Err("plugin execution exceeds sandbox ceiling".into());
        }
        Ok(PluginPolicyPermit { _lock: lock })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn intersection_never_reallows_denied_binaries_or_widens_tier() {
        let host = SandboxPluginBinaryPolicy {
            allowed_executables: Some(vec!["reader".into(), "writer".into()]),
            denied_executables: vec!["writer".into()],
            max_tier: Some(PluginBinaryTier::Write),
        };
        let node = SandboxPluginBinaryPolicy {
            allowed_executables: Some(vec!["reader".into(), "writer".into(), "other".into()]),
            denied_executables: vec![],
            max_tier: Some(PluginBinaryTier::Read),
        };
        let effective = host.intersect(&node);
        assert!(effective.permits("reader", PluginBinaryTier::Read));
        assert!(!effective.permits("writer", PluginBinaryTier::Read));
        assert!(!effective.permits("other", PluginBinaryTier::Read));
        assert!(!effective.permits("reader", PluginBinaryTier::Write));
    }

    #[test]
    fn host_authority_persists_narrowing_and_enforces_both_limits() {
        let dir = tempfile::tempdir().unwrap();
        let authority = PluginPolicyAuthority::open(dir.path(), PluginBinaryTier::Write).unwrap();
        authority
            .narrow(&SandboxPluginBinaryPolicy {
                allowed_executables: Some(vec!["reader".into()]),
                max_tier: Some(PluginBinaryTier::Read),
                ..Default::default()
            })
            .unwrap();
        let reopened = PluginPolicyAuthority::open(dir.path(), PluginBinaryTier::Write).unwrap();
        assert!(
            reopened
                .narrow(&SandboxPluginBinaryPolicy::default())
                .unwrap_err()
                .contains("cannot be widened")
        );
        assert!(reopened.authorize("reader", PluginBinaryTier::Read).is_ok());
        assert!(
            reopened
                .authorize("writer", PluginBinaryTier::Read)
                .unwrap_err()
                .contains("sandbox")
        );
        assert!(
            reopened
                .authorize("reader", PluginBinaryTier::Write)
                .unwrap_err()
                .contains("sandbox")
        );
        assert!(
            reopened
                .authorize("reader", PluginBinaryTier::Admin)
                .unwrap_err()
                .contains("trust")
        );
    }

    #[test]
    fn handoff_permit_prevents_ceiling_changes_until_released() {
        use std::{sync::mpsc, time::Duration};

        let dir = tempfile::tempdir().unwrap();
        let authority = PluginPolicyAuthority::open(dir.path(), PluginBinaryTier::Write).unwrap();
        let permit = authority
            .authorize_handoff("reader", PluginBinaryTier::Read)
            .unwrap();
        let path = dir.path().to_owned();
        let (started_tx, started_rx) = mpsc::channel();
        let (done_tx, done_rx) = mpsc::channel();
        let worker = std::thread::spawn(move || {
            let other = PluginPolicyAuthority::open(&path, PluginBinaryTier::Write).unwrap();
            started_tx.send(()).unwrap();
            let result = other.narrow(&SandboxPluginBinaryPolicy {
                denied_executables: vec!["reader".into()],
                ..Default::default()
            });
            done_tx.send(result).unwrap();
        });
        started_rx.recv().unwrap();
        assert!(done_rx.recv_timeout(Duration::from_millis(50)).is_err());
        drop(permit);
        done_rx
            .recv_timeout(Duration::from_secs(5))
            .unwrap()
            .unwrap();
        worker.join().unwrap();
        assert!(
            authority
                .authorize_handoff("reader", PluginBinaryTier::Read)
                .is_err()
        );
    }
}
