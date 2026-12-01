//! Fixed system speech transport and private output custody.
use super::{LIMIT, Ports, invalid};
use noko_adapter::command_result::{AdmittedExecution, run_admitted_with_custody};
use noko_fsafe::{FileKind, Identity, OwnerCheck, Root, check_owner_policy, current_euid};
use noko_procrun::{CommandSpec, TerminationProfile};
use noko_session::AdapterError;
use std::{
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, SystemTime},
};
use tokio_util::sync::CancellationToken;

const SAY: &str = "/usr/bin/say";
const OUTPUT: &str = "speech.wav";

#[derive(Clone)]
pub(in crate::builtin_execution) struct AppleSay {
    pub identity: Identity,
}
impl AppleSay {
    pub(in crate::builtin_execution) fn admit() -> Result<Self, AdapterError> {
        Ok(Self {
            identity: verify_system_binary(Path::new(SAY), None)?,
        })
    }
}

fn verify_system_binary(path: &Path, expected: Option<Identity>) -> Result<Identity, AdapterError> {
    let parent = path.parent().ok_or_else(invalid)?;
    for ancestor in parent.ancestors() {
        let dir = Root::open(ancestor, true, None).map_err(|_| invalid())?;
        let info = dir.stat_at("").map_err(|_| invalid())?.info;
        if info.kind != FileKind::Directory || info.uid != 0 || info.mode & 0o022 != 0 {
            return Err(invalid());
        }
    }
    let dir = Root::open(parent, true, None).map_err(|_| invalid())?;
    if !dir.is_read_only_mount().map_err(|_| invalid())? {
        return Err(invalid());
    }
    let leaf = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(invalid)?;
    let (_fd, identity) = dir
        .open_executable_descriptor(leaf)
        .map_err(|_| invalid())?;
    let info = dir.stat_at(leaf).map_err(|_| invalid())?.info;
    if info.kind != FileKind::Regular
        || info.identity != identity
        || info.uid != 0
        || info.mode & 0o022 != 0
        || info.mode & 0o111 == 0
        || expected.is_some_and(|value| value != identity)
    {
        return Err(invalid());
    }
    Ok(identity)
}

struct AppleStage {
    parent: Arc<Root>,
    dir: Root,
    name: String,
    identity: Identity,
    path: PathBuf,
}
impl AppleStage {
    fn create(parent: Arc<Root>) -> Result<Self, AdapterError> {
        let name = format!(".tts-stage-{}", uuid::Uuid::new_v4());
        parent.mkdir_at(&name, 0o700).map_err(|_| invalid())?;
        let dir = parent.open_dir(&name).map_err(|_| invalid())?;
        let identity = dir.identity();
        let mut stage = Self {
            parent,
            dir,
            name,
            identity,
            path: PathBuf::new(),
        };
        let info = stage.dir.stat_at("").map_err(|_| invalid())?.info;
        check_owner_policy(
            &info,
            &OwnerCheck {
                want_dir: true,
                require_single_link: false,
                allowed_perm: Some(0o700),
            },
            current_euid(),
        )
        .map_err(|_| invalid())?;
        if stage.dir.has_extended_acl().map_err(|_| invalid())? {
            return Err(invalid());
        }
        let path = stage.dir.stable_path().map_err(|_| invalid())?;
        if Root::open(&path, true, None)
            .map_err(|_| invalid())?
            .identity()
            != identity
        {
            return Err(invalid());
        }
        let mut next = None;
        for ancestor in path.ancestors() {
            let dir = Root::open(ancestor, true, None).map_err(|_| invalid())?;
            let info = dir.stat_at("").map_err(|_| invalid())?.info;
            if info.kind != FileKind::Directory || (info.uid != 0 && info.uid != current_euid()) {
                return Err(invalid());
            }
            if info.mode & 0o022 != 0
                && !(info.uid == 0 && info.mode & 0o1000 != 0 && next == Some(current_euid()))
            {
                return Err(invalid());
            }
            next = Some(info.uid);
        }
        let output = path.join(OUTPUT);
        let text = output.to_str().ok_or_else(invalid)?;
        if text.chars().any(char::is_control) {
            return Err(invalid());
        }
        stage.path = path;
        Ok(stage)
    }
    fn read(&self) -> Result<Vec<u8>, AdapterError> {
        self.dir.require_identity().map_err(|_| invalid())?;
        if self
            .parent
            .stat_at(&self.name)
            .map_err(|_| invalid())?
            .info
            .identity
            != self.identity
            || self.dir.names_at("").map_err(|_| invalid())? != [OUTPUT]
        {
            return Err(invalid());
        }
        let bytes = self
            .dir
            .read_admitted_output(OUTPUT, LIMIT)
            .map_err(|_| invalid())?;
        if bytes.len() <= 44 || !bytes.starts_with(b"RIFF") || bytes.get(8..12) != Some(b"WAVE") {
            return Err(invalid());
        }
        Ok(bytes)
    }
}
impl Drop for AppleStage {
    fn drop(&mut self) {
        let _ = self.dir.unlink_at(OUTPUT);
        let _ = self.dir.remove_tree_contents();
        let _ = self
            .parent
            .remove_private_empty_dir_at(&self.name, self.identity);
    }
}

pub(super) async fn synthesize(
    text: &str,
    voice: Option<&str>,
    root: Arc<Root>,
    ports: &Ports,
    timeout: Duration,
    cancel: &CancellationToken,
) -> Result<Vec<u8>, AdapterError> {
    if voice.is_some_and(|v| {
        v.is_empty()
            || v.len() > 64
            || v.starts_with('-')
            || v == "?"
            || !v
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b" _. -".contains(&b))
    }) {
        return Err(invalid());
    }
    if cancel.is_cancelled() {
        return Err(invalid());
    }
    let apple = ports.apple.as_ref().ok_or_else(invalid)?;
    let stage = Arc::new(AppleStage::create(root)?);
    let mut spec = CommandSpec::new(SAY);
    spec.args = vec![
        "-o".into(),
        stage.path.join(OUTPUT).to_str().ok_or_else(invalid)?.into(),
        "--file-format=WAVE".into(),
        "--data-format=LEI16@22050".into(),
    ];
    if let Some(voice) = voice {
        spec.args.push(format!("--voice={voice}"));
    }
    spec.args.extend(["-f".into(), "-".into()]);
    spec.inherit_env = false;
    spec.stdin = Some(text.as_bytes().to_vec());
    spec.termination = TerminationProfile::KillGroupAlways;
    spec.stdout_limit = Some(0);
    spec.stderr_limit = Some(0);
    spec.output_limit = Some(0);
    spec.deadline = SystemTime::now().checked_add(timeout).map(Into::into);
    verify_system_binary(Path::new(SAY), Some(apple.identity))?;
    let report = run_admitted_with_custody(AdmittedExecution {
        lifecycle: &ports.lifecycle,
        pool: &ports.pool,
        runner: &ports.runner,
        weight: 1,
        deadline: tokio::time::Instant::now() + timeout,
        spec,
        cancel,
        custody: Some(stage.clone() as Arc<dyn Send + Sync>),
    })
    .await?;
    if cancel.is_cancelled() {
        return Err(invalid());
    }
    let output = report.result.map_err(|_| invalid())?;
    if output.exit_code != 0
        || output.signaled
        || output.truncated
        || output.survivors != 0
        || !output.stdout.is_empty()
        || !output.stderr.is_empty()
    {
        return Err(invalid());
    }
    stage.read()
}

#[cfg(test)]
mod tests;
