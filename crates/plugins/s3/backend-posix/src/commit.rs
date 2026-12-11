use std::{io::Write, os::fd::AsFd, sync::Arc};

use noko_plugin_s3_core::{BackendError, DurabilityMode};
use rustix::fs::{self, AtFlags, FileType, Mode, OFlags};

/// An operation at the durable publish boundary.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SyncEvent {
    FileSync,
    PublishRename,
    DirSync,
}
/// Failure points used to exercise interrupted commits.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CrashPoint {
    AfterStagingWrite,
    AfterCommitRecord,
    AfterPublishBeforeCleanup,
    AfterLinkBeforeUnlink,
}
/// Observes operations and may inject a failure before an operation is attempted.
pub trait SyncTraceHook: Send + Sync {
    fn on_event(&self, event: SyncEvent) -> Result<(), BackendError>;
    fn on_crash_point(&self, point: CrashPoint) -> Result<(), BackendError>;
}
/// A hook that allows all operations.
pub struct NoopTraceHook;
impl SyncTraceHook for NoopTraceHook {
    fn on_event(&self, _: SyncEvent) -> Result<(), BackendError> {
        Ok(())
    }
    fn on_crash_point(&self, _: CrashPoint) -> Result<(), BackendError> {
        Ok(())
    }
}
/// Injects a failure at a selected operation or crash point.
#[derive(Default)]
pub struct FaultInjector {
    pub event: Option<SyncEvent>,
    pub crash_point: Option<CrashPoint>,
}
impl SyncTraceHook for FaultInjector {
    fn on_event(&self, event: SyncEvent) -> Result<(), BackendError> {
        if self.event == Some(event) {
            Err(BackendError::Internal)
        } else {
            Ok(())
        }
    }
    fn on_crash_point(&self, point: CrashPoint) -> Result<(), BackendError> {
        if self.crash_point == Some(point) {
            Err(BackendError::Internal)
        } else {
            Ok(())
        }
    }
}
/// Performs an atomic fd-relative publish with mode-dependent synchronization.
pub struct PosixCommitOps {
    mode: DurabilityMode,
    hook: Arc<dyn SyncTraceHook>,
}
impl PosixCommitOps {
    pub fn new(mode: DurabilityMode, hook: Arc<dyn SyncTraceHook>) -> Self {
        Self { mode, hook }
    }
    /// Write and publish one leaf below the pinned directory.
    pub fn commit(&self, parent: impl AsFd, leaf: &str, bytes: &[u8]) -> Result<(), BackendError> {
        self.commit_inner(parent, leaf, bytes, false)
    }
    /// Publish only if the destination does not exist.
    pub fn commit_new(
        &self,
        parent: impl AsFd,
        leaf: &str,
        bytes: &[u8],
    ) -> Result<(), BackendError> {
        self.commit_inner(parent, leaf, bytes, true)
    }
    fn commit_inner(
        &self,
        parent: impl AsFd,
        leaf: &str,
        bytes: &[u8],
        create_only: bool,
    ) -> Result<(), BackendError> {
        if !noko_fsafe::valid_rel(leaf) || leaf.contains('/') {
            return Err(BackendError::InvalidObjectKey);
        }
        match fs::statat(&parent, leaf, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(stat) if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile => {
                return Err(BackendError::AccessDenied);
            }
            Ok(_) | Err(rustix::io::Errno::NOENT) => (),
            Err(_) => return Err(BackendError::AccessDenied),
        }
        let temp = format!(".s3-gateway-{}.tmp", uuid::Uuid::new_v4());
        let fd = fs::openat(
            &parent,
            temp.as_str(),
            OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::from_raw_mode(0o600),
        )
        .map_err(|_| BackendError::Internal)?;
        let mut file = std::fs::File::from(fd);
        let record = temp.trim_end_matches(".tmp").to_owned() + crate::recovery::RECORD_SUFFIX;
        let mut published = false;
        let mut crashed = false;
        let result = (|| {
            file.write_all(bytes).map_err(|_| BackendError::Internal)?;
            if let Err(error) = self.hook.on_crash_point(CrashPoint::AfterStagingWrite) {
                crashed = true;
                return Err(error);
            }
            if self.mode != DurabilityMode::Relaxed {
                self.hook.on_event(SyncEvent::FileSync)?;
                fs::fsync(&file).map_err(|_| BackendError::Internal)?;
            }
            let record_fd = fs::openat(
                &parent,
                record.as_str(),
                OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::from_raw_mode(0o600),
            )
            .map_err(|_| BackendError::Internal)?;
            std::fs::File::from(record_fd)
                .write_all(leaf.as_bytes())
                .map_err(|_| BackendError::Internal)?;
            if let Err(error) = self.hook.on_crash_point(CrashPoint::AfterCommitRecord) {
                crashed = true;
                return Err(error);
            }
            self.hook.on_event(SyncEvent::PublishRename)?;
            if create_only {
                fs::linkat(&parent, temp.as_str(), &parent, leaf, AtFlags::empty())
                    .map_err(link_error)?;
                published = true;
                if let Err(error) = self.hook.on_crash_point(CrashPoint::AfterLinkBeforeUnlink) {
                    crashed = true;
                    return Err(error);
                }
                if let Err(error) = fs::unlinkat(&parent, temp.as_str(), AtFlags::empty()) {
                    eprintln!("S3 committed object staging cleanup failed: {error}");
                }
            } else {
                fs::renameat(&parent, temp.as_str(), &parent, leaf)
                    .map_err(|_| BackendError::Internal)?;
                published = true;
            }
            if let Err(error) = self
                .hook
                .on_crash_point(CrashPoint::AfterPublishBeforeCleanup)
            {
                crashed = true;
                return Err(error);
            }
            if self.mode == DurabilityMode::Strict {
                self.hook.on_event(SyncEvent::DirSync)?;
                fs::fsync(&parent).map_err(|_| BackendError::Internal)?;
            }
            fs::unlinkat(&parent, record.as_str(), AtFlags::empty())
                .map_err(|_| BackendError::Internal)?;
            Ok(())
        })();
        if result.is_err() && !published && !crashed {
            let _ = fs::unlinkat(&parent, temp.as_str(), AtFlags::empty());
            let _ = fs::unlinkat(&parent, record.as_str(), AtFlags::empty());
        }
        result
    }
}

fn link_error(error: rustix::io::Errno) -> BackendError {
    if error == rustix::io::Errno::EXIST {
        BackendError::PreconditionFailed
    } else if error == rustix::io::Errno::PERM || error == rustix::io::Errno::NOTSUP {
        BackendError::Unsupported
    } else {
        BackendError::Internal
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unsupported_hard_links_are_reported_clearly() {
        assert_eq!(
            link_error(rustix::io::Errno::PERM),
            BackendError::Unsupported
        );
        assert_eq!(
            link_error(rustix::io::Errno::NOTSUP),
            BackendError::Unsupported
        );
        assert_eq!(
            link_error(rustix::io::Errno::EXIST),
            BackendError::PreconditionFailed
        );
    }
}
