//! File-backed storage for scrubbed hook captures.
use std::{
    io::{Seek, SeekFrom, Write},
    path::PathBuf,
};

use noko_flock::{LockFile, LockMode};
use noko_fsafe::{
    OwnerCheck, PrivateDirOptions, Root, check_owner_policy, current_euid, ensure_private_dir,
};
use noko_hook::{Capture, HookError, Sink, Vendor};
use serde_json::json;

use super::Composition;

pub(crate) struct HookSink {
    path: PathBuf,
}

impl Composition {
    pub(crate) fn hook_sink(&self) -> HookSink {
        HookSink {
            path: self.app_root.join("hooks").join("captures.jsonl"),
        }
    }
}

impl Sink for HookSink {
    fn record(&mut self, capture: Capture) -> Result<(), HookError> {
        let vendor = match capture.vendor {
            Vendor::Codex => "codex",
            Vendor::Claude => "claude",
            Vendor::Cursor => "cursor",
            Vendor::Gemini => "gemini",
        };
        let mut value = json!({
            "vendor": vendor,
            "event": capture.event,
            "session_id": capture.session_id,
            "context": {
                "workflow_id": capture.context.workflow_id,
                "workflow_execution_id": capture.context.workflow_execution_id,
                "node_id": capture.context.node_id,
                "node_execution_id": capture.context.node_execution_id,
                "manager_session_id": capture.context.manager_session_id,
                "agent_backend": capture.context.agent_backend,
            },
            "payload": capture.payload,
        });
        value.sort_all_objects();
        let mut bytes = serde_json::to_vec(&value).map_err(|_| HookError::Sink)?;
        bytes.push(b'\n');
        let parent = self.path.parent().ok_or(HookError::Sink)?;
        #[cfg(target_os = "macos")]
        let options = PrivateDirOptions {
            allow_root_owned_symlinks: vec!["/var".into(), "/tmp".into()],
        };
        #[cfg(not(target_os = "macos"))]
        let options = PrivateDirOptions::default();
        ensure_private_dir(parent, &options).map_err(|_| HookError::Sink)?;
        let canonical = parent.canonicalize().map_err(|_| HookError::Sink)?;
        let root = Root::open(&canonical, true, None).map_err(|_| HookError::Sink)?;
        let dir = root.stat_at("").map_err(|_| HookError::Sink)?;
        check_owner_policy(
            &dir.info,
            &OwnerCheck {
                want_dir: true,
                require_single_link: false,
                allowed_perm: Some(0o700),
            },
            current_euid(),
        )
        .map_err(|_| HookError::Sink)?;
        let (mut file, info) = root
            .open_lock_file("captures.jsonl", 0o600)
            .map_err(|_| HookError::Sink)?;
        check_owner_policy(
            &info,
            &OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            },
            current_euid(),
        )
        .map_err(|_| HookError::Sink)?;
        let lock = LockFile::from_file(file.try_clone().map_err(|_| HookError::Sink)?);
        lock.lock(LockMode::Exclusive)
            .map_err(|_| HookError::Sink)?;
        file.seek(SeekFrom::End(0))
            .and_then(|_| file.write_all(&bytes))
            .map_err(|_| HookError::Sink)
    }
}
