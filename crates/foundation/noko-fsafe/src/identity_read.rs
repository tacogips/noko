//! Descriptor-bound admission of private credentials.
use crate::{FaultPoint, FsafeError, Identity, OwnerCheck, Root, split_leaf, sys_unix};
use rustix::fs::{self, Mode, OFlags};

// Admission hooks and filesystem errors can contain caller-supplied paths. Keep
// the diagnostic useful without copying those values into the combined error.
fn safe_error_description(error: &FsafeError) -> String {
    match error {
        FsafeError::Io { op, source, .. } => match source.raw_os_error() {
            Some(code) => format!("{op} failed (OS error {code})"),
            None => format!("{op} failed ({:?})", source.kind()),
        },
        FsafeError::FaultInjected(point, _) => format!("fault injected at {point:?}"),
        _ => error.to_string(),
    }
}

impl Root {
    /// Read a private single-link file and return the identity of the descriptor read.
    ///
    /// This does not guarantee that the pathname continues to name the file, and
    /// therefore does not authorize a subsequent pathname-based rename or removal.
    pub fn read_private_with_identity(
        &self,
        rel: &str,
        max_bytes: u64,
    ) -> Result<(Vec<u8>, Identity), FsafeError> {
        self.read_pinned_file(
            rel,
            max_bytes,
            Some(&OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            }),
            None,
            true,
        )
    }

    /// Move a private file into a quarantine name after checking its identity.
    ///
    /// Both names must be in the same pinned, private directory. Callers must
    /// serialize cooperating writers and reserve the quarantine name for the
    /// duration of their transaction. On admission failure this attempts to
    /// restore the entry without overwriting a concurrent destination; if that
    /// fails, the entry remains in quarantine and both errors are reported.
    pub fn quarantine_if_identity(
        &self,
        rel: &str,
        quarantine: &str,
        expected: Identity,
    ) -> Result<(), FsafeError> {
        let (directory, leaf) = split_leaf(rel)?;
        let (other_directory, other_leaf) = split_leaf(quarantine)?;
        if directory != other_directory || leaf == other_leaf {
            return Err(FsafeError::InvalidPath);
        }
        let parent = self.open_dir(&directory)?;
        self.hook(FaultPoint::BeforeRename, rel)?;
        sys_unix::rename_exclusive(&parent.fd, &leaf, &parent.fd, &other_leaf)?;
        let check = || -> Result<(), FsafeError> {
            self.hook(FaultPoint::BeforeVerification, quarantine)?;
            let fd = sys_unix::retry(|| {
                fs::openat(
                    &parent.fd,
                    other_leaf.as_str(),
                    OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
                    Mode::empty(),
                )
            })
            .map_err(|error| sys_unix::error("open quarantine", quarantine, error))?;
            let info = sys_unix::info(&fd)?;
            if info.identity != expected {
                return Err(FsafeError::IdentityChanged);
            }
            crate::check_owner_policy(
                &info,
                &OwnerCheck {
                    want_dir: false,
                    require_single_link: true,
                    allowed_perm: Some(0o600),
                },
                crate::current_euid(),
            )?;
            if sys_unix::has_extended_acl(&fd)? {
                return Err(FsafeError::PermissiveMode);
            }
            Ok(())
        };
        if let Err(error) = check() {
            if let Err(restore) =
                sys_unix::rename_exclusive(&parent.fd, &other_leaf, &parent.fd, &leaf)
            {
                return Err(FsafeError::Io {
                    op: "quarantine admission and restore",
                    path: "<redacted>".into(),
                    source: std::io::Error::other(format!(
                        "admission: {}; restore: {}",
                        safe_error_description(&error),
                        safe_error_description(&restore)
                    )),
                });
            }
            return Err(error);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};
    use std::sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    };

    struct SwapBeforeRename {
        path: std::path::PathBuf,
        done: AtomicBool,
    }
    impl crate::FaultHooks for SwapBeforeRename {
        fn at(&self, point: FaultPoint, _: &str) -> Result<(), FsafeError> {
            if point == FaultPoint::BeforeRename && !self.done.swap(true, Ordering::SeqCst) {
                std::fs::rename(self.path.join("token"), self.path.join("original")).unwrap();
                std::fs::rename(self.path.join("replacement"), self.path.join("token")).unwrap();
            }
            Ok(())
        }
    }

    struct BlockRestore {
        path: std::path::PathBuf,
        change_mode: bool,
    }

    impl crate::FaultHooks for BlockRestore {
        fn at(&self, point: FaultPoint, _: &str) -> Result<(), FsafeError> {
            if point == FaultPoint::BeforeVerification {
                std::fs::write(self.path.join("secret-token"), b"replacement").unwrap();
                if self.change_mode {
                    std::fs::set_permissions(
                        self.path.join("secret-quarantine"),
                        std::fs::Permissions::from_mode(0o644),
                    )
                    .unwrap();
                }
            }
            Ok(())
        }
    }

    #[test]
    fn quarantine_reports_admission_and_restore_failure_without_paths() {
        for change_mode in [false, true] {
            let temp = tempfile::tempdir().unwrap();
            let path = temp.path().join("secret-token");
            std::fs::write(&path, b"old").unwrap();
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
            let root = Root::open(
                temp.path(),
                false,
                Some(Arc::new(BlockRestore {
                    path: temp.path().to_owned(),
                    change_mode,
                })),
            )
            .unwrap();
            let (_, mut identity) = root.read_private_with_identity("secret-token", 32).unwrap();
            if !change_mode {
                identity.ino = identity.ino.wrapping_add(1);
            }
            let error = root
                .quarantine_if_identity("secret-token", "secret-quarantine", identity)
                .unwrap_err();
            let message = error.to_string();
            let admission = if change_mode {
                "permissions are too permissive"
            } else {
                "filesystem identity changed"
            };
            assert!(message.contains(admission), "{message}");
            assert!(message.contains("destination already exists"), "{message}");
            assert!(!message.contains("secret-"), "{message}");
            assert!(
                !message.contains(&*temp.path().to_string_lossy()),
                "{message}"
            );
            assert_eq!(std::fs::read(&path).unwrap(), b"replacement");
            assert_eq!(
                std::fs::read(temp.path().join("secret-quarantine")).unwrap(),
                b"old"
            );
        }
    }

    #[test]
    fn quarantine_restores_unexpected_identity() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("token");
        std::fs::write(&path, b"old").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let root = Root::open(temp.path(), false, None).unwrap();
        let (_, identity) = root.read_private_with_identity("token", 32).unwrap();
        let wrong = Identity {
            dev: identity.dev,
            ino: identity.ino.wrapping_add(1),
        };
        assert!(matches!(
            root.quarantine_if_identity("token", "quarantine", wrong),
            Err(FsafeError::IdentityChanged)
        ));
        assert_eq!(std::fs::read(&path).unwrap(), b"old");
        assert!(!temp.path().join("quarantine").exists());
        root.quarantine_if_identity("token", "quarantine", identity)
            .unwrap();
        assert_eq!(
            std::fs::read(temp.path().join("quarantine")).unwrap(),
            b"old"
        );
    }

    #[test]
    fn concurrent_rename_does_not_quarantine_replacement() {
        let temp = tempfile::tempdir().unwrap();
        for (name, content) in [("token", b"old".as_slice()), ("replacement", b"new")] {
            let path = temp.path().join(name);
            std::fs::write(&path, content).unwrap();
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
        }
        let hook = Arc::new(SwapBeforeRename {
            path: temp.path().to_owned(),
            done: AtomicBool::new(false),
        });
        let root = Root::open(temp.path(), false, Some(hook)).unwrap();
        let (_, identity) = root.read_private_with_identity("token", 32).unwrap();
        assert!(matches!(
            root.quarantine_if_identity("token", "quarantine", identity),
            Err(FsafeError::IdentityChanged)
        ));
        assert_eq!(std::fs::read(temp.path().join("token")).unwrap(), b"new");
        assert_eq!(std::fs::read(temp.path().join("original")).unwrap(), b"old");
        assert!(!temp.path().join("quarantine").exists());
    }

    #[test]
    fn private_read_checks_identity_and_admission() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("token");
        std::fs::write(&path, b"synthetic").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let root = Root::open(temp.path(), false, None).unwrap();
        let (bytes, identity) = root.read_private_with_identity("token", 32).unwrap();
        assert_eq!(bytes, b"synthetic");
        assert_eq!(root.stat_at("token").unwrap().info.identity, identity);
        assert!(matches!(
            root.read_private_with_identity("token", 1),
            Err(FsafeError::TooLarge)
        ));
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert!(matches!(
            root.read_private_with_identity("token", 32),
            Err(FsafeError::PermissiveMode)
        ));
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        std::fs::hard_link(&path, temp.path().join("alias")).unwrap();
        assert!(matches!(
            root.read_private_with_identity("token", 32),
            Err(FsafeError::HardLinked)
        ));
        symlink("token", temp.path().join("link")).unwrap();
        assert!(root.read_private_with_identity("link", 32).is_err());
    }
}
