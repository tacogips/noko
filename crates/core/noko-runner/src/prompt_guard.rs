//! Pure prompt-budget and spill-selection rules.

use noko_session::outputschema::grapheme;

/// Default maximum prompt size in UTF-8 bytes.
pub const DEFAULT_PROMPT_MAX_BYTES: usize = 400_000;
/// Minimum size of a spillable item in bytes.
pub const MIN_SPILL_BYTES: usize = 4096;
/// Maximum number of extended grapheme clusters shown in a spill preview.
pub const PREVIEW_GRAPHEMES: usize = 256;

/// Calculates the budget, preferring node configuration over workflow defaults.
#[must_use]
pub fn prompt_budget(node: Option<usize>, defaults: Option<usize>) -> usize {
    node.or(defaults).unwrap_or(DEFAULT_PROMPT_MAX_BYTES)
}

/// Measures the larger prompt variant together with the system prompt.
#[must_use]
pub fn prompt_bytes(system: &str, fresh: &str, resumed: &str) -> usize {
    system.len().saturating_add(fresh.len().max(resumed.len()))
}

/// Only local, unsandboxed, unrestricted CLI agents may spill prompts.
#[must_use]
pub fn spill_allowed(local_cli: bool, sandboxed: bool, restricted: bool) -> bool {
    local_cli && !sandboxed && !restricted
}

/// Selects the smallest eligible candidate covering excess, else the largest.
/// The returned value is the index in `lengths`.
#[must_use]
pub fn choose_spill_candidate(lengths: &[usize], excess: usize) -> Option<usize> {
    let mut selected: Option<usize> = None;
    for (index, &length) in lengths.iter().enumerate() {
        if length < MIN_SPILL_BYTES {
            continue;
        }
        let covers = length.saturating_sub(PREVIEW_GRAPHEMES) >= excess;
        selected = match selected {
            None => Some(index),
            Some(previous) => {
                let previous_length = lengths[previous];
                let previous_covers = previous_length.saturating_sub(PREVIEW_GRAPHEMES) >= excess;
                if (covers && !previous_covers)
                    || (covers && previous_covers && length < previous_length)
                    || (!covers && !previous_covers && length > previous_length)
                {
                    Some(index)
                } else {
                    Some(previous)
                }
            }
        };
    }
    selected
}

/// Returns a preview containing at most 256 extended grapheme clusters.
#[must_use]
pub fn spill_preview(value: &str) -> &str {
    if grapheme::count(value) <= PREVIEW_GRAPHEMES {
        return value;
    }
    let mut previous = 0;
    for offset in value
        .char_indices()
        .map(|(offset, _)| offset)
        .skip(1)
        .chain(std::iter::once(value.len()))
    {
        if grapheme::count(&value[..offset]) > PREVIEW_GRAPHEMES {
            return &value[..previous];
        }
        previous = offset;
    }
    value
}

/// A failed or conflicting prompt spill.
#[derive(Debug, thiserror::Error)]
pub enum PromptSpillError {
    #[error("prompt spill collides with existing content")]
    PolicyBlocked,
    #[error("prompt spill I/O failed: {0}")]
    Io(#[from] noko_fsafe::FsafeError),
    #[error("prompt spill serialization failed: {0}")]
    Serialization(#[from] serde_json::Error),
}

/// Write JSON prompt content into an already-pinned session/step spill directory.
/// A successful return is the relative content-addressed filename. Existing files
/// are reused only when their descriptor-checked metadata and content match.
pub fn spill_prompt(root: &noko_fsafe::Root, content: &str) -> Result<String, PromptSpillError> {
    let bytes = serde_json::to_vec(content)?;
    let digest = ring::digest::digest(&ring::digest::SHA256, &bytes);
    let mut name = String::with_capacity(69);
    for byte in digest.as_ref() {
        use std::fmt::Write;
        let _ = write!(name, "{byte:02x}");
    }
    name.push_str(".json");
    let check_existing = || -> Result<bool, PromptSpillError> {
        let policy = noko_fsafe::OwnerCheck {
            want_dir: false,
            require_single_link: true,
            allowed_perm: Some(0o600),
        };
        match root.read_file_checked(&name, bytes.len() as u64, &policy) {
            Ok(existing) if existing == bytes => Ok(true),
            Ok(_)
            | Err(
                noko_fsafe::FsafeError::TooLarge
                | noko_fsafe::FsafeError::Symlink
                | noko_fsafe::FsafeError::NotRegular
                | noko_fsafe::FsafeError::SpecialFile
                | noko_fsafe::FsafeError::NotOwner
                | noko_fsafe::FsafeError::PermissiveMode
                | noko_fsafe::FsafeError::HardLinked,
            ) => Err(PromptSpillError::PolicyBlocked),
            Err(noko_fsafe::FsafeError::Io { ref source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                Ok(false)
            }
            Err(error) => Err(PromptSpillError::Io(error)),
        }
    };
    if check_existing()? {
        return Ok(name);
    }
    let staging = format!(".spill-{}", uuid::Uuid::new_v4());
    root.write_atomic(&staging, &bytes, 0o600)?;
    match root.rename_exclusive(&staging, &name) {
        Ok(()) => Ok(name),
        Err(error) => {
            let _ = root.remove_file(&staging);
            if matches!(error, noko_fsafe::FsafeError::AlreadyExists) {
                return if check_existing()? {
                    Ok(name)
                } else {
                    Err(PromptSpillError::PolicyBlocked)
                };
            }
            Err(PromptSpillError::Io(error))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn byte_budget_and_spill_selection_follow_policy() {
        assert_eq!(prompt_budget(None, None), 400_000);
        assert_eq!(prompt_budget(Some(8), Some(7)), 8);
        assert_eq!(prompt_bytes("漢", "é", "abc"), 6);
        assert!(spill_allowed(true, false, false));
        assert!(!spill_allowed(true, true, false));
        assert_eq!(
            choose_spill_candidate(&[4095, 5000, 6000, 7000], 5000),
            Some(2)
        );
        assert_eq!(choose_spill_candidate(&[4095, 5000, 6000], 9000), Some(2));
        assert_eq!(choose_spill_candidate(&[1, 4095], 1), None);
    }

    #[test]
    fn preview_preserves_combining_marks_at_boundary() {
        let input = format!("{}e\u{301}z", "x".repeat(255));
        let preview = spill_preview(&input);
        assert_eq!(grapheme::count(preview), 256);
        assert!(preview.ends_with("e\u{301}"));
    }
    #[cfg(unix)]
    #[test]
    fn spill_is_private_and_reuses_identical_content() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let root = noko_fsafe::Root::open(dir.path(), false, None).unwrap();
        let file = spill_prompt(&root, "sensitive prompt").unwrap();
        assert_eq!(spill_prompt(&root, "sensitive prompt").unwrap(), file);
        assert_eq!(
            std::fs::metadata(dir.path().join(&file))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
        std::fs::write(dir.path().join(&file), b"different").unwrap();
        assert!(matches!(
            spill_prompt(&root, "sensitive prompt"),
            Err(PromptSpillError::PolicyBlocked)
        ));
        assert_eq!(std::fs::read(dir.path().join(file)).unwrap(), b"different");
    }

    #[cfg(unix)]
    #[test]
    fn spill_rejects_unsafe_existing_files() {
        use std::os::unix::fs::{PermissionsExt, symlink};
        let dir = tempfile::tempdir().unwrap();
        let root = noko_fsafe::Root::open(dir.path(), false, None).unwrap();
        let name = spill_prompt(&root, "sensitive").unwrap();
        let path = dir.path().join(&name);
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert!(matches!(
            spill_prompt(&root, "sensitive"),
            Err(PromptSpillError::PolicyBlocked)
        ));
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let link = dir.path().join("hard-link");
        std::fs::hard_link(&path, &link).unwrap();
        assert!(matches!(
            spill_prompt(&root, "sensitive"),
            Err(PromptSpillError::PolicyBlocked)
        ));
        std::fs::remove_file(&link).unwrap();
        std::fs::remove_file(&path).unwrap();
        symlink("missing", &path).unwrap();
        assert!(matches!(
            spill_prompt(&root, "sensitive"),
            Err(PromptSpillError::PolicyBlocked)
        ));
    }

    #[cfg(unix)]
    #[test]
    fn concurrent_spills_leave_no_staging_files() {
        let dir = tempfile::tempdir().unwrap();
        std::thread::scope(|scope| {
            for _ in 0..8 {
                let path = dir.path();
                scope.spawn(move || {
                    let root = noko_fsafe::Root::open(path, false, None).unwrap();
                    spill_prompt(&root, "same prompt").unwrap();
                });
            }
        });
        assert!(std::fs::read_dir(dir.path()).unwrap().all(|entry| {
            !entry
                .unwrap()
                .file_name()
                .to_string_lossy()
                .starts_with(".spill-")
        }));
    }

    #[cfg(unix)]
    #[test]
    fn competing_rename_reuses_winner_and_removes_staging() {
        use noko_fsafe::{FaultHooks, FaultPoint, FsafeError};
        use std::{
            os::unix::fs::PermissionsExt,
            path::PathBuf,
            sync::{
                Arc,
                atomic::{AtomicBool, Ordering},
            },
        };

        struct PublishWinner {
            path: PathBuf,
            bytes: Vec<u8>,
            called: AtomicBool,
        }
        impl FaultHooks for PublishWinner {
            fn at(&self, point: FaultPoint, rel: &str) -> Result<(), FsafeError> {
                if point == FaultPoint::BeforeRename && rel.starts_with(".spill-") {
                    std::fs::write(&self.path, &self.bytes).unwrap();
                    std::fs::set_permissions(&self.path, std::fs::Permissions::from_mode(0o600))
                        .unwrap();
                    self.called.store(true, Ordering::SeqCst);
                }
                Ok(())
            }
        }
        let dir = tempfile::tempdir().unwrap();
        let bytes = serde_json::to_vec("race").unwrap();
        let digest = ring::digest::digest(&ring::digest::SHA256, &bytes);
        let name = format!(
            "{}.json",
            digest
                .as_ref()
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect::<String>()
        );
        let hook = Arc::new(PublishWinner {
            path: dir.path().join(&name),
            bytes,
            called: AtomicBool::new(false),
        });
        let root = noko_fsafe::Root::open(dir.path(), false, Some(hook.clone())).unwrap();
        assert_eq!(spill_prompt(&root, "race").unwrap(), name);
        assert!(hook.called.load(Ordering::SeqCst));
        let entries: Vec<_> = std::fs::read_dir(dir.path())
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0], name.as_str());
    }
}
