//! Preliminary executable pinning for the seekable media substrate.
//!
//! Pinning alone is not admission: the capability self-test must succeed before
//! these tools may be used by a production route.
use noko_adapter::command_result::{
    AdmittedExecution, CommandLifecycle, run_admitted_with_custody,
};
use noko_fsafe::{FileInfo, FileKind, Identity, Root, current_euid};
use noko_procrun::ProcessRunner;
use noko_sandbox::AdmissionPool;
use noko_session::AdapterError;
use std::time::Duration;
use std::{
    os::fd::OwnedFd,
    path::{Path, PathBuf},
    sync::Arc,
};
use tokio_util::sync::CancellationToken;

use super::MediaToolGrant;

/// A pinned path; this is not yet a capability-admitted tool.
#[derive(Clone)]
pub(super) struct PinnedTool {
    pub path: PathBuf,
    identity: FileInfo,
    _descriptor: Arc<OwnedFd>,
}

/// A tool whose path and fd-protocol capability have been admitted.
pub(super) struct AdmittedTool {
    pin: PinnedTool,
}

impl AdmittedTool {
    pub fn path(&self) -> &Path {
        &self.pin.path
    }

    pub fn recheck(&self) -> Result<(), AdapterError> {
        self.pin.recheck()
    }
}

fn invalid() -> AdapterError {
    AdapterError("media tool unavailable".into())
}

/// A pinned pair is not usable until its asynchronous capability test succeeds.
#[derive(Clone)]
pub(in crate::builtin_execution) struct PinnedTools {
    ffmpeg: PinnedTool,
    ffprobe: PinnedTool,
}

pub(super) struct AdmittedTools {
    pub ffmpeg: AdmittedTool,
    pub ffprobe: AdmittedTool,
}

pub(super) struct AdmissionContext<'a> {
    pub parent: Arc<Root>,
    pub parent_path: &'a Path,
    pub runner: &'a Arc<dyn ProcessRunner>,
    pub pool: &'a Arc<AdmissionPool>,
    pub lifecycle: &'a Arc<CommandLifecycle>,
    pub timeout: Duration,
    pub cancel: &'a CancellationToken,
}

impl PinnedTools {
    pub(super) fn recheck(&self) -> Result<(), AdapterError> {
        self.ffmpeg.recheck()?;
        self.ffprobe.recheck()
    }

    pub fn pin(grant: &MediaToolGrant) -> Result<Self, AdapterError> {
        Ok(Self {
            ffmpeg: PinnedTool::pin(&grant.ffmpeg)?,
            ffprobe: PinnedTool::pin(&grant.ffprobe)?,
        })
    }

    pub fn identity(&self) -> String {
        let value = serde_json::json!({"ffmpeg": self.ffmpeg.identity_value(), "ffprobe": self.ffprobe.identity_value()});
        super::custody::fingerprint(&value)
    }

    pub(super) async fn admit(
        self,
        context: AdmissionContext<'_>,
    ) -> Result<AdmittedTools, AdapterError> {
        let AdmissionContext {
            parent,
            parent_path,
            runner,
            pool,
            lifecycle,
            timeout,
            cancel,
        } = context;
        if timeout.is_zero()
            || cancel.is_cancelled()
            || parent_path.canonicalize().ok().as_deref() != Some(parent_path)
            || Root::open(parent_path, true, None)
                .map_err(|_| invalid())?
                .identity()
                != parent.identity()
        {
            return Err(invalid());
        }
        let stage = Arc::new(SelfTestStage::create(parent, parent_path)?);
        let input = stage
            .root
            .open_readonly_descriptor_at_identity(
                "input",
                44 + 4000,
                stage.input.ok_or_else(invalid)?,
            )
            .map_err(|_| invalid())?;
        let spec = super::ffmpeg::spec(
            &self.ffprobe.path,
            &stage.work,
            input,
            super::ffmpeg::Operation::Probe,
            timeout,
        )?;
        let deadline = tokio::time::Instant::now()
            .checked_add(timeout)
            .ok_or_else(invalid)?;
        self.ffprobe.recheck()?;
        self.ffmpeg.recheck()?;
        let report = run_admitted_with_custody(AdmittedExecution {
            lifecycle,
            pool,
            runner,
            weight: 1,
            deadline,
            spec,
            cancel,
            custody: Some(stage),
        })
        .await;
        self.ffprobe.recheck()?;
        self.ffmpeg.recheck()?;
        let result = report?.result.map_err(|_| invalid())?;
        if cancel.is_cancelled()
            || result.exit_code != 0
            || result.signaled
            || result.truncated
            || result.survivors != 0
            || result.stdout.len() > 65536
            || result.stderr.len() > 65536
        {
            return Err(invalid());
        }
        let value: serde_json::Value =
            serde_json::from_slice(&result.stdout).map_err(|_| invalid())?;
        let audio = value
            .get("streams")
            .and_then(|v| v.as_array())
            .is_some_and(|streams| {
                streams
                    .iter()
                    .any(|s| s.get("codec_type").and_then(|v| v.as_str()) == Some("audio"))
            });
        let duration = value
            .get("format")
            .and_then(|v| v.get("duration"))
            .and_then(|v| v.as_str())
            .and_then(|v| v.parse::<f64>().ok());
        if !audio || !duration.is_some_and(|v| v.is_finite() && (0.24..=0.26).contains(&v)) {
            return Err(invalid());
        }
        Ok(AdmittedTools {
            ffmpeg: AdmittedTool { pin: self.ffmpeg },
            ffprobe: AdmittedTool { pin: self.ffprobe },
        })
    }
}

struct SelfTestStage {
    parent: Arc<Root>,
    name: String,
    root: Root,
    identity: Identity,
    work: PathBuf,
    work_identity: Option<Identity>,
    input: Option<Identity>,
}
impl SelfTestStage {
    fn create(parent: Arc<Root>, parent_path: &Path) -> Result<Self, AdapterError> {
        let name = format!(".media-tool-test-{}", uuid::Uuid::new_v4());
        parent.mkdir_at(&name, 0o700).map_err(|_| invalid())?;
        let root = parent.open_dir(&name).map_err(|_| invalid())?;
        let identity = root.identity();
        let mut stage = Self {
            parent,
            work: parent_path.join(&name).join("work"),
            name,
            root,
            identity,
            work_identity: None,
            input: None,
        };
        let info = stage.root.stat_at("").map_err(|_| invalid())?.info;
        if info.kind != FileKind::Directory
            || info.uid != current_euid()
            || info.mode & 0o777 != 0o700
            || stage.root.has_extended_acl().map_err(|_| invalid())?
        {
            return Err(invalid());
        }
        stage.root.mkdir_at("work", 0o700).map_err(|_| invalid())?;
        let work = stage.root.open_dir("work").map_err(|_| invalid())?;
        let info = work.stat_at("").map_err(|_| invalid())?.info;
        stage.work_identity = Some(info.identity);
        if info.kind != FileKind::Directory
            || info.uid != current_euid()
            || info.mode & 0o777 != 0o700
            || work.has_extended_acl().map_err(|_| invalid())?
        {
            return Err(invalid());
        }
        let mut wav = Vec::with_capacity(4044);
        wav.extend_from_slice(b"RIFF");
        wav.extend_from_slice(&4036u32.to_le_bytes());
        wav.extend_from_slice(b"WAVEfmt ");
        wav.extend_from_slice(&16u32.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes());
        wav.extend_from_slice(&8000u32.to_le_bytes());
        wav.extend_from_slice(&16000u32.to_le_bytes());
        wav.extend_from_slice(&2u16.to_le_bytes());
        wav.extend_from_slice(&16u16.to_le_bytes());
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&4000u32.to_le_bytes());
        wav.resize(4044, 0);
        stage
            .root
            .write_atomic_without_acl("input", &wav, 0o600)
            .map_err(|_| invalid())?;
        stage.input = Some(
            stage
                .root
                .stat_at("input")
                .map_err(|_| invalid())?
                .info
                .identity,
        );
        Ok(stage)
    }
}
impl Drop for SelfTestStage {
    fn drop(&mut self) {
        if self.root.stat_at("input").is_ok_and(|v| {
            Some(v.info.identity) == self.input
                && v.info.kind == FileKind::Regular
                && v.info.nlink == 1
        }) {
            let _ = self.root.unlink_at("input");
        }
        if let Some(identity) = self.work_identity {
            let _ = self.root.remove_private_empty_dir_at("work", identity);
        }
        let _ = self
            .parent
            .remove_private_empty_dir_at(&self.name, self.identity);
    }
}

impl PinnedTool {
    fn identity_value(&self) -> serde_json::Value {
        serde_json::json!({"path":self.path,"device":self.identity.identity.dev,"inode":self.identity.identity.ino,"size":self.identity.size,"mode":self.identity.mode})
    }

    /// Reject paths writable by the invoking user, including any ancestor.
    pub fn pin(path: &Path) -> Result<Self, AdapterError> {
        if current_euid() == 0
            || !path.is_absolute()
            || path.canonicalize().ok().as_deref() != Some(path)
        {
            return Err(invalid());
        }
        let parent = path.parent().ok_or_else(invalid)?;
        for ancestor in parent.ancestors() {
            let root = Root::open(ancestor, true, None).map_err(|_| invalid())?;
            let info = root.stat_at("").map_err(|_| invalid())?.info;
            if info.kind != FileKind::Directory || info.uid != 0 || info.mode & 0o022 != 0 {
                return Err(invalid());
            }
        }
        let root = Root::open(parent, true, None).map_err(|_| invalid())?;
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or_else(invalid)?;
        let before = root.stat_at(name).map_err(|_| invalid())?.info;
        if before.kind != FileKind::Regular
            || before.uid != 0
            || before.mode & 0o022 != 0
            || before.nlink != 1
        {
            return Err(invalid());
        }
        let (fd, identity) = root
            .open_executable_descriptor(name)
            .map_err(|_| invalid())?;
        let after = root.stat_at(name).map_err(|_| invalid())?.info;
        if before != after || identity != after.identity {
            return Err(invalid());
        }
        Ok(Self {
            path: path.to_owned(),
            identity: after,
            _descriptor: Arc::new(fd),
        })
    }

    pub fn recheck(&self) -> Result<(), AdapterError> {
        let current = Self::pin(&self.path)?;
        if current.identity != self.identity {
            return Err(invalid());
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::PinnedTool;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn rejects_writable_ancestor_even_if_tool_is_unchanged() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("tool");
        std::fs::write(&path, b"fixture").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert!(PinnedTool::pin(&path).is_err());
    }
    struct ProbeFake {
        good: bool,
    }
    impl noko_procrun::ProcessRunner for ProbeFake {
        fn run<'a>(
            &'a self,
            _: noko_procrun::CommandSpec,
            _: tokio_util::sync::CancellationToken,
        ) -> std::pin::Pin<
            Box<
                dyn std::future::Future<
                        Output = Result<noko_procrun::RunResult, noko_procrun::ProcrunError>,
                    > + Send
                    + 'a,
            >,
        > {
            unreachable!()
        }
        fn run_with_shutdown<'a>(
            &'a self,
            spec: noko_procrun::CommandSpec,
            _: tokio_util::sync::CancellationToken,
        ) -> std::pin::Pin<
            Box<dyn std::future::Future<Output = noko_procrun::ProcessReport> + Send + 'a>,
        > {
            Box::pin(async move {
                assert_eq!(spec.extra_files.len(), 1);
                assert!(spec.args.windows(2).any(|pair| pair == ["-fd", "3"]));
                assert!(spec.args.iter().any(|s| s == "fd:"));
                assert!(!spec.inherit_env && spec.env.is_empty() && spec.stdin.is_none());
                assert_eq!(spec.stdout_limit, Some(65536));
                let output = if self.good {
                    br#"{"streams":[{"codec_type":"audio"}],"format":{"duration":"0.250000"}}"#
                        .as_slice()
                } else {
                    br#"{"streams":[],"format":{}}"#.as_slice()
                };
                noko_procrun::ProcessReport {
                    result: Ok(noko_procrun::RunResult {
                        stdout: output.to_vec(),
                        ..Default::default()
                    }),
                    shutdown: noko_procrun::ShutdownProof::ConfirmedStopped,
                    owner: None,
                }
            })
        }
    }
    #[tokio::test]
    async fn synthetic_capability_admission_requires_audio_and_duration() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().canonicalize().unwrap();
        let root = std::sync::Arc::new(noko_fsafe::Root::open(&path, true, None).unwrap());
        let program = std::path::Path::new("/usr/bin/true")
            .canonicalize()
            .unwrap();
        let grant = super::MediaToolGrant {
            ffmpeg: program.clone(),
            ffprobe: program,
        };
        let pool = std::sync::Arc::new(
            noko_sandbox::AdmissionPool::new(
                &path.join("pool"),
                1,
                std::time::Duration::from_secs(5),
                std::time::Duration::ZERO,
            )
            .unwrap(),
        );
        let lifecycle =
            std::sync::Arc::new(noko_adapter::command_result::CommandLifecycle::default());
        for good in [true, false] {
            let pins = super::PinnedTools::pin(&grant).unwrap();
            let identity = pins.identity();
            assert_eq!(identity.len(), 64);
            let runner: std::sync::Arc<dyn noko_procrun::ProcessRunner> =
                std::sync::Arc::new(ProbeFake { good });
            let result = pins
                .admit(super::AdmissionContext {
                    parent: root.clone(),
                    parent_path: &path,
                    runner: &runner,
                    pool: &pool,
                    lifecycle: &lifecycle,
                    timeout: std::time::Duration::from_secs(2),
                    cancel: &tokio_util::sync::CancellationToken::new(),
                })
                .await;
            assert_eq!(result.is_ok(), good);
        }
        assert!(
            root.names_at("")
                .unwrap()
                .iter()
                .all(|name| !name.starts_with(".media-tool-test-"))
        );
    }
}

#[cfg(test)]
#[path = "../../../tests/support/protected_media_tools.rs"]
mod protected_media_smoke;
