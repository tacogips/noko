//! Shared authorization of pinned plugin executables at process handoff.
use std::path::{Path, PathBuf};

use noko_app_core::sandbox_policy::{PluginBinaryTier, PluginPolicyAuthority, PluginPolicyPermit};
use noko_plugin::{
    manifest::PluginId,
    registry::{ManifestDigest, PluginStore, PluginTrustTier},
};

/// Determine the minimum binary tier for declared host scopes.
pub fn required_tier(scopes: &[String], write_cwd: bool) -> Result<PluginBinaryTier, String> {
    let tier =
        noko_plugin::manifest::required_trust_tier(scopes.iter().map(String::as_str), write_cwd)
            .map_err(|error| error.to_string())?;
    Ok(match tier {
        PluginTrustTier::Read => PluginBinaryTier::Read,
        PluginTrustTier::Write => PluginBinaryTier::Write,
        PluginTrustTier::Emit => PluginBinaryTier::Admin,
    })
}

/// A plugin launch was refused because the owner has not approved its required tier.
#[derive(Debug)]
pub struct TrustTierRequired {
    plugin: PluginId,
}

impl std::fmt::Display for TrustTierRequired {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            formatter,
            "plugin execution exceeds trust tier; run `noko plugin trust {}`",
            self.plugin
        )
    }
}

impl std::error::Error for TrustTierRequired {}

/// Failure to establish the pinned launch policy.
#[derive(Debug)]
pub enum PinnedLaunchError {
    TrustTierRequired(TrustTierRequired),
    Other(String),
}

impl std::fmt::Display for PinnedLaunchError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::TrustTierRequired(error) => std::fmt::Display::fmt(error, formatter),
            Self::Other(error) => formatter.write_str(error),
        }
    }
}

impl std::error::Error for PinnedLaunchError {}

impl From<String> for PinnedLaunchError {
    fn from(error: String) -> Self {
        Self::Other(error)
    }
}

impl From<&str> for PinnedLaunchError {
    fn from(error: &str) -> Self {
        Self::Other(error.to_owned())
    }
}

impl From<PinnedLaunchError> for String {
    fn from(error: PinnedLaunchError) -> Self {
        error.to_string()
    }
}

/// Registry-pinned trust tier and host policy for an executable.
pub struct PinnedLaunchPolicy {
    authority: PluginPolicyAuthority,
    executable: PathBuf,
    expected: ManifestDigest,
    requested: PluginBinaryTier,
}

impl PinnedLaunchPolicy {
    /// Open the pinned policy for an admitted executable.
    pub fn new(
        root: &Path,
        stores: &[&PluginStore],
        id: &PluginId,
        executable: &Path,
        requested: PluginBinaryTier,
    ) -> Result<Self, PinnedLaunchError> {
        let mut found = None;
        let mut seen = std::collections::BTreeSet::new();
        for store in stores {
            if !seen.insert(store.path()) {
                continue;
            }
            let snapshot = store.read().map_err(|e| e.to_string())?;
            if let Some(record) = snapshot.get(id) {
                let Some(expected) = record.binary_digest(executable) else {
                    continue;
                };
                let tier = match record.trust_tier().ok_or("plugin trust tier unavailable")? {
                    PluginTrustTier::Read => PluginBinaryTier::Read,
                    PluginTrustTier::Write => PluginBinaryTier::Write,
                    PluginTrustTier::Emit => PluginBinaryTier::Admin,
                };
                if found.replace((expected, tier)).is_some() {
                    return Err("ambiguous plugin registration".into());
                }
            }
        }
        let (expected, tier) = found.ok_or("plugin binary digest unavailable")?;
        if requested > tier {
            return Err(PinnedLaunchError::TrustTierRequired(TrustTierRequired {
                plugin: id.clone(),
            }));
        }
        let policy = Self {
            authority: PluginPolicyAuthority::open(root, tier)?,
            executable: executable.to_owned(),
            expected,
            requested,
        };
        drop(policy.authorize(executable)?);
        Ok(policy)
    }

    /// Authorize the executable and hold the ceiling lock during handoff.
    pub fn authorize(&self, path: &Path) -> Result<PluginPolicyPermit, String> {
        if path != self.executable {
            return Err("plugin executable changed".into());
        }
        let bytes = std::fs::read(path).map_err(|e| e.to_string())?;
        if ManifestDigest::of(&bytes) != self.expected {
            return Err("plugin binary digest changed".into());
        }
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or("invalid executable")?;
        self.authority.authorize_handoff(name, self.requested)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_app_core::sandbox_policy::SandboxPluginBinaryPolicy;
    use noko_plugin::registry::PluginRecord;
    use std::collections::BTreeMap;

    #[test]
    fn shared_launch_policy_rejects_tier_ceiling_and_changed_binary() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let store = PluginStore::create(&root.join("store")).unwrap();
        let binary = root.join("writer");
        std::fs::write(&binary, b"original").unwrap();
        let id = PluginId::parse("fixture").unwrap();
        let mut record = PluginRecord::linked(
            id.clone(),
            root.clone(),
            chrono::Utc::now(),
            ManifestDigest::of(b"manifest"),
        )
        .unwrap();
        record.set_binary_policy(
            PluginTrustTier::Read,
            BTreeMap::from([(binary.clone(), ManifestDigest::of(b"original"))]),
        );
        store.update(|snapshot| snapshot.insert(record)).unwrap();
        assert!(
            PinnedLaunchPolicy::new(
                &root,
                &[&store, &store],
                &id,
                &binary,
                PluginBinaryTier::Read
            )
            .is_ok()
        );
        let refusal =
            PinnedLaunchPolicy::new(&root, &[&store], &id, &binary, PluginBinaryTier::Write)
                .err()
                .unwrap();
        assert!(matches!(refusal, PinnedLaunchError::TrustTierRequired(_)));
        assert!(refusal.to_string().contains("noko plugin trust fixture"));
        store
            .update(|snapshot| {
                let record = snapshot.get_mut(&id).unwrap();
                record.set_binary_policy(
                    PluginTrustTier::Write,
                    BTreeMap::from([(binary.clone(), ManifestDigest::of(b"original"))]),
                );
                Ok(())
            })
            .unwrap();
        assert!(
            PinnedLaunchPolicy::new(&root, &[&store], &id, &binary, PluginBinaryTier::Write)
                .is_ok()
        );
        let authority = PluginPolicyAuthority::open(&root, PluginBinaryTier::Admin).unwrap();
        authority
            .narrow(&SandboxPluginBinaryPolicy {
                denied_executables: vec!["writer".into()],
                ..Default::default()
            })
            .unwrap();
        assert!(
            PinnedLaunchPolicy::new(&root, &[&store], &id, &binary, PluginBinaryTier::Read)
                .err()
                .unwrap()
                .to_string()
                .contains("ceiling")
        );
        std::fs::write(&binary, b"changed").unwrap();
        assert!(
            PinnedLaunchPolicy::new(&root, &[&store], &id, &binary, PluginBinaryTier::Read)
                .err()
                .unwrap()
                .to_string()
                .contains("digest changed")
        );
    }
}

#[cfg(test)]
mod tier_tests {
    use super::*;

    #[test]
    fn scope_classes_are_ordered_and_unknown_is_rejected() {
        assert_eq!(
            required_tier(&["kv:read".into()], false).unwrap(),
            PluginBinaryTier::Read
        );
        assert_eq!(
            required_tier(&["kv:write".into()], false).unwrap(),
            PluginBinaryTier::Write
        );
        assert_eq!(
            required_tier(&["event:emit:example".into()], false).unwrap(),
            PluginBinaryTier::Admin
        );
        assert_eq!(required_tier(&[], true).unwrap(), PluginBinaryTier::Write);
        assert!(required_tier(&["kv:unknown".into()], false).is_err());
        assert!(required_tier(&["kv:writeall".into()], false).is_err());
        assert!(required_tier(&["x:writer:read".into()], false).is_err());
    }
}
