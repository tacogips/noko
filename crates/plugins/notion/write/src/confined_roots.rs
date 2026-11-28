//! Confined reads for local file uploads.
use std::path::{Path, PathBuf};

use noko_fsafe::Root;
use noko_plugin_notion_core::MAX_TRANSFER_BYTES;
use noko_tool_kit::EnvMap;

/// A failure to satisfy the local upload policy.
#[derive(Debug, thiserror::Error)]
#[error("policy_blocked: local upload path is not authorized")]
pub struct PolicyBlocked;

/// Canonical roots accepted by the host and explicitly requested by the workflow.
pub struct ConfinedRoots {
    working_dir: PathBuf,
    effective: Vec<PathBuf>,
}

fn canonical_directory(path: &Path) -> Result<PathBuf, PolicyBlocked> {
    let result = path.canonicalize().map_err(|_| PolicyBlocked)?;
    if !result.is_dir() {
        return Err(PolicyBlocked);
    }
    Ok(result)
}

impl ConfinedRoots {
    /// Construct the policy from injected host environment and requested roots.
    pub fn from_env(env: &EnvMap, requested: &[PathBuf]) -> Result<Self, PolicyBlocked> {
        let working = env
            .get("NOKO_WORKFLOW_WORKING_DIR")
            .map(PathBuf::from)
            .ok_or(PolicyBlocked)?;
        if !working.is_absolute() {
            return Err(PolicyBlocked);
        }
        let working_dir = canonical_directory(&working)?;
        let mut base = vec![working_dir.clone()];
        if let Some(artifact) = env.get("NOKO_ARTIFACT_DIR") {
            let path = Path::new(artifact);
            if !path.is_absolute() {
                return Err(PolicyBlocked);
            }
            base.push(canonical_directory(path)?);
        }
        let mut authorized = base.clone();
        if let Some(extra) = env.get("NOKO_PLUGIN_ALLOWED_READ_ROOTS") {
            for root in std::env::split_paths(extra) {
                if !root.is_absolute() {
                    return Err(PolicyBlocked);
                }
                authorized.push(canonical_directory(&root)?);
            }
        }
        let mut effective = base;
        for root in requested {
            let resolved = if root.is_absolute() {
                root.clone()
            } else {
                working_dir.join(root)
            };
            let canonical = canonical_directory(&resolved)?;
            if !authorized.iter().any(|host| canonical.starts_with(host)) {
                return Err(PolicyBlocked);
            }
            effective.push(canonical);
        }
        Ok(Self {
            working_dir,
            effective,
        })
    }

    /// Read a nonempty bounded file beneath an authorized root using pinned directory walks.
    pub fn read(&self, path: &Path) -> Result<Vec<u8>, PolicyBlocked> {
        let resolved = if path.is_absolute() {
            path.to_path_buf()
        } else {
            self.working_dir.join(path)
        };
        let canonical = resolved.canonicalize().map_err(|_| PolicyBlocked)?;
        for root in &self.effective {
            let Ok(relative) = canonical.strip_prefix(root) else {
                continue;
            };
            let Some(relative) = relative.to_str() else {
                return Err(PolicyBlocked);
            };
            let pinned = Root::open(root, false, None).map_err(|_| PolicyBlocked)?;
            let bytes = pinned
                .read_file(relative, MAX_TRANSFER_BYTES as u64)
                .map_err(|_| PolicyBlocked)?;
            return if bytes.is_empty() {
                Err(PolicyBlocked)
            } else {
                Ok(bytes)
            };
        }
        Err(PolicyBlocked)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn relative_files_use_working_directory_and_outside_roots_are_denied() {
        let work = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        std::fs::write(work.path().join("ok"), b"data").unwrap();
        std::fs::write(work.path().join("empty"), b"").unwrap();
        let mut env = EnvMap::new();
        env.insert(
            "NOKO_WORKFLOW_WORKING_DIR".into(),
            work.path().to_string_lossy().into_owned(),
        );
        let roots = ConfinedRoots::from_env(&env, &[]).unwrap();
        assert_eq!(roots.read(Path::new("ok")).unwrap(), b"data");
        assert!(roots.read(Path::new("empty")).is_err());
        assert!(ConfinedRoots::from_env(&env, &[outside.path().to_path_buf()]).is_err());
        env.remove("NOKO_WORKFLOW_WORKING_DIR");
        assert!(ConfinedRoots::from_env(&env, &[]).is_err());
    }
}
