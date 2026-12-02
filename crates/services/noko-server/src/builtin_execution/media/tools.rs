//! Container image admission and capability checks.
use super::{MediaToolGrant, container::MediaContainerRunner};
use noko_fsafe::{FileKind, Identity, Root, current_euid};
use noko_session::AdapterError;
use std::{
    path::{Path, PathBuf},
    sync::{Arc, LazyLock},
    time::{Duration, SystemTime},
};
use tokio_util::sync::CancellationToken;

fn invalid() -> AdapterError {
    AdapterError("media tool unavailable".into())
}

#[derive(Clone)]
pub(in crate::builtin_execution) struct ToolProfile {
    grant: MediaToolGrant,
    identity: String,
}
pub(super) struct AdmittedTool {
    program: PathBuf,
}
impl AdmittedTool {
    #[cfg(test)]
    pub(super) fn test_tool(path: &str) -> Self {
        Self {
            program: path.into(),
        }
    }
    pub fn program(&self) -> &Path {
        &self.program
    }
}
pub(super) struct AdmittedTools {
    pub ffmpeg: AdmittedTool,
    pub ffprobe: AdmittedTool,
}
type AdmissionCell = tokio::sync::OnceCell<Arc<AdmittedTools>>;
type AdmissionCache = std::collections::HashMap<(String, String), Arc<AdmissionCell>>;
static ADMISSIONS: LazyLock<tokio::sync::Mutex<AdmissionCache>> =
    LazyLock::new(|| tokio::sync::Mutex::new(AdmissionCache::new()));

pub(super) struct AdmissionContext<'a> {
    pub parent: Arc<Root>,
    pub parent_path: &'a Path,
    pub runner: &'a Arc<dyn MediaContainerRunner>,
    pub timeout: Duration,
    pub cancel: &'a CancellationToken,
}
impl ToolProfile {
    pub fn new(grant: &MediaToolGrant) -> Result<Self, AdapterError> {
        for path in [&grant.ffmpeg, &grant.ffprobe] {
            if !path.is_absolute()
                || path.to_str().is_none()
                || path
                    .components()
                    .any(|c| matches!(c, std::path::Component::ParentDir))
            {
                return Err(invalid());
            }
        }
        if grant.ffmpeg == grant.ffprobe {
            return Err(invalid());
        }
        let limits = grant.profile.limits();
        let identity = super::custody::fingerprint(&serde_json::json!({
            "runtime": match grant.profile.runtime() {
                noko_sandbox::ContainerRuntime::Docker => "docker",
                noko_sandbox::ContainerRuntime::Podman => "podman",
                noko_sandbox::ContainerRuntime::AppleContainer => "apple-container",
            },
            "runner": grant.profile.runner_path(), "image": grant.profile.image().as_str(),
            "docker_host": grant.profile.docker_host(),
            "limits": {"memory_mib": limits.memory_mib, "cpus": limits.cpus, "pids": limits.pids,
                "timeout_secs": limits.timeout.as_secs(), "timeout_nanos": limits.timeout.subsec_nanos(),
                "minimum_free_mib": limits.minimum_free_mib},
            "ffmpeg": grant.ffmpeg, "ffprobe": grant.ffprobe,
        }));
        Ok(Self {
            grant: grant.clone(),
            identity,
        })
    }
    pub fn identity(&self) -> String {
        self.identity.clone()
    }
    pub(super) async fn admit(
        &self,
        context: AdmissionContext<'_>,
    ) -> Result<Arc<AdmittedTools>, AdapterError> {
        let AdmissionContext {
            parent,
            parent_path,
            runner,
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
        let deadline = SystemTime::now().checked_add(timeout).ok_or_else(invalid)?;
        let inspected = runner
            .inspect(cancel.clone(), deadline)
            .await
            .map_err(|error| AdapterError(format!("media tool unavailable: {error:?}")))?;
        let key = (self.identity.clone(), inspected);
        let cell = {
            let mut cached = ADMISSIONS.lock().await;
            if cached.len() >= 128 {
                cached.retain(|_, cell| cell.get().is_none());
            }
            cached.entry(key).or_default().clone()
        };
        let init = cell.get_or_try_init(|| async {
            let stage = Arc::new(SelfTestStage::create(parent, parent_path)?);
            let input = (parent_path.join(&stage.name), stage.identity);
            super::tool_probe::admit(
                runner,
                &self.grant.ffmpeg,
                &self.grant.ffprobe,
                input,
                stage,
                deadline,
                cancel,
            )
            .await?;
            Ok::<_, AdapterError>(Arc::new(AdmittedTools {
                ffmpeg: AdmittedTool {
                    program: self.grant.ffmpeg.clone(),
                },
                ffprobe: AdmittedTool {
                    program: self.grant.ffprobe.clone(),
                },
            }))
        });
        let remaining = deadline
            .duration_since(SystemTime::now())
            .map_err(|_| invalid())?;
        tokio::select! {
            _ = cancel.cancelled() => Err(invalid()),
            result = tokio::time::timeout(remaining, init) => result.map_err(|_| invalid())?.cloned(),
        }
    }
}
struct SelfTestStage {
    parent: Arc<Root>,
    name: String,
    root: Root,
    identity: Identity,
    work_identity: Option<Identity>,
    input: Option<Identity>,
    path: PathBuf,
}
impl SelfTestStage {
    fn create(parent: Arc<Root>, parent_path: &Path) -> Result<Self, AdapterError> {
        let name = format!(".media-tool-test-{}", uuid::Uuid::new_v4());
        parent.mkdir_at(&name, 0o700).map_err(|_| invalid())?;
        let root = parent.open_dir(&name).map_err(|_| invalid())?;
        let identity = root.identity();
        let mut stage = Self {
            parent,
            path: parent_path.join(&name),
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
        let info = stage.root.stat_at("input").map_err(|_| invalid())?.info;
        stage.input = Some(info.identity);
        let file = std::fs::File::from(
            stage
                .root
                .open_private_writable_descriptor("input")
                .map_err(|_| invalid())?,
        );
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
        let before = file.metadata().map_err(|_| invalid())?;
        if before.dev() != info.identity.dev || before.ino() != info.identity.ino {
            return Err(invalid());
        }
        file.set_permissions(std::fs::Permissions::from_mode(0o444))
            .map_err(|_| invalid())?;
        file.sync_all().map_err(|_| invalid())?;
        let after = file.metadata().map_err(|_| invalid())?;
        let current = stage.root.stat_at("input").map_err(|_| invalid())?.info;
        if after.dev() != info.identity.dev
            || after.ino() != info.identity.ino
            || after.mode() & 0o777 != 0o444
            || current.identity != info.identity
            || current.mode & 0o777 != 0o444
            || current.nlink != 1
            || current.kind != FileKind::Regular
            || current.size != wav.len() as u64
        {
            return Err(invalid());
        }
        super::stage::set_stage_mode(&stage.path, stage.identity, 0o711)?;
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
        if super::stage::set_stage_mode(&self.path, self.identity, 0o700).is_ok() {
            let _ = self
                .parent
                .remove_private_empty_dir_at(&self.name, self.identity);
        }
    }
}

#[cfg(all(test, target_os = "linux"))]
#[path = "../../../tests/support/container_media_tools.rs"]
mod container_media_tools;
