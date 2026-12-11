//! Verification of untrusted Git bundle deltas before review submission.
use std::{io::Read, path::Path, process::Command};

/// Evidence that the advertised commit was verified in a quarantined Git repository.
///
/// ```compile_fail
/// let proof = noko_tasks::ValidatedBundle::new("unvalidated");
/// ```
///
/// ```compile_fail
/// let proof = noko_tasks::ValidatedBundle { head_sha: "unvalidated".into() };
/// ```
#[derive(Debug)]
pub struct ValidatedBundle {
    head_sha: String,
    item: crate::WorkItemId,
    epoch: u64,
}

impl ValidatedBundle {
    pub(crate) fn matches(&self, item: &crate::WorkItemId, epoch: u64) -> bool {
        &self.item == item && self.epoch == epoch
    }

    pub(crate) fn head_sha(&self) -> &str {
        &self.head_sha
    }
}

/// Verify a GitBundleDelta and its advertised commit before constructing a proof.
///
/// The bundle is copied and verified inside a fresh quarantine directory created
/// under `quarantine_parent`, which the caller supplies (library code does not
/// consult the process environment for scratch locations).
pub fn validate_git_bundle_delta(
    bundle: &Path,
    head_sha: &str,
    integration_base: &Path,
    quarantine_parent: &Path,
    item: &crate::WorkItemId,
    epoch: u64,
) -> Result<ValidatedBundle, crate::TaskError> {
    fn invalid(message: &str) -> crate::TaskError {
        crate::TaskError::InvalidInput(message.into())
    }
    if !matches!(head_sha.len(), 40 | 64) || !head_sha.bytes().all(|c| c.is_ascii_hexdigit()) {
        return Err(invalid("invalid bundle head"));
    }
    let root = quarantine_parent.join(format!("noko-bundle-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir(&root).map_err(|_| invalid("cannot create bundle quarantine"))?;
    let result = (|| {
        const LIMIT: u64 = 256 * 1024 * 1024;
        let mut source = std::fs::File::open(bundle).map_err(|_| invalid("cannot open bundle"))?;
        let snapshot = root.join("input.bundle");
        let mut target = std::fs::File::create(&snapshot)
            .map_err(|_| invalid("cannot create bundle snapshot"))?;
        let copied = std::io::copy(&mut source.by_ref().take(LIMIT + 1), &mut target)
            .map_err(|_| invalid("cannot copy bundle"))?;
        if copied > LIMIT {
            return Err(invalid("bundle exceeds size limit"));
        }
        drop(target);
        let run_at = |dir: &Path, args: &[&str]| -> Result<String, crate::TaskError> {
            let output = Command::new("git")
                .current_dir(dir)
                .env_clear()
                .env("PATH", "/usr/bin:/bin")
                .env("HOME", &root)
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .env("GIT_TERMINAL_PROMPT", "0")
                .args([
                    "-c",
                    "core.hooksPath=/dev/null",
                    "-c",
                    "core.fsmonitor=false",
                ])
                .args(args)
                .output()
                .map_err(|_| invalid("cannot execute git"))?;
            if !output.status.success() {
                return Err(invalid("bundle verification failed"));
            }
            String::from_utf8(output.stdout).map_err(|_| invalid("invalid git output"))
        };
        let run = |args: &[&str]| run_at(&root, args);
        let path = snapshot
            .to_str()
            .ok_or_else(|| invalid("invalid quarantine path"))?;
        let base = integration_base
            .to_str()
            .ok_or_else(|| invalid("invalid integration base path"))?;
        let repo = root.join("base.git");
        let repo_path = repo
            .to_str()
            .ok_or_else(|| invalid("invalid quarantine path"))?;
        run(&["clone", "--bare", "--no-hardlinks", "--", base, repo_path])?;
        // Run subsequent commands inside the independent clone, which supplies
        // prerequisite objects without allowing changes to the integration repo.
        let run = |args: &[&str]| run_at(&repo, args);
        run(&["bundle", "verify", path])?;
        let heads = run(&["bundle", "list-heads", path])?;
        if !heads
            .lines()
            .any(|line| line.split_whitespace().next() == Some(head_sha))
        {
            return Err(invalid("bundle does not advertise head"));
        }
        run(&["bundle", "unbundle", path])?;
        run(&["cat-file", "-e", &format!("{head_sha}^{{commit}}")])?;
        run(&["fsck", "--strict", "--no-reflogs", head_sha])?;
        Ok(ValidatedBundle {
            head_sha: head_sha.to_owned(),
            item: *item,
            epoch,
        })
    })();
    std::fs::remove_dir_all(root).map_err(|_| invalid("cannot remove bundle quarantine"))?;
    result
}
