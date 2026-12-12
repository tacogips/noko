//! The record of the host authority a run held.
use noko_session::SessionId;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};

/// Written to `<artifact_root>/host-grants/<sessionId>.json` as soon as the
/// session is known, because the repository can change before the run ends and
/// whatever its outcome is.
pub(super) struct HostGrants {
    grants: Value,
    root: PathBuf,
    recorded: bool,
}

impl HostGrants {
    /// Create the record directory before anything runs, so an unusable artifact
    /// root fails the run before the authority can be used.
    pub(super) fn prepare(
        push: bool,
        working: &Path,
        artifact_root: &Path,
    ) -> std::io::Result<Self> {
        let repository = working
            .canonicalize()
            .unwrap_or_else(|_| working.to_path_buf());
        let root = artifact_root.join("host-grants");
        std::fs::create_dir_all(&root)?;
        Ok(Self {
            grants: json!({"git": {"commit": true, "push": push, "repository": repository}}),
            root,
            recorded: false,
        })
    }

    pub(super) fn value(&self) -> &Value {
        &self.grants
    }

    /// Persist and report the grants once per run.
    pub(super) fn record(&mut self, id: &SessionId, mode: &str) -> std::io::Result<()> {
        if self.recorded {
            return Ok(());
        }
        let record = json!({"sessionId": id.as_str(), "hostGrants": self.grants});
        std::fs::write(
            self.root.join(format!("{}.json", id.as_str())),
            sorted(record),
        )?;
        self.recorded = true;
        match mode {
            "jsonl" => println!(
                "{}",
                sorted(json!({"type":"host_grants", "hostGrants": self.grants}))
            ),
            "text" => eprintln!("host grants: {}", self.grants),
            _ => {}
        }
        Ok(())
    }
}

/// JSON text with sorted keys.
fn sorted(mut value: Value) -> String {
    value.sort_all_objects();
    value.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn record_and_event_keys_are_sorted() {
        let directory = tempfile::tempdir().unwrap();
        let mut grants = HostGrants {
            grants: json!({"git": {"push": false, "commit": true, "repository": "/r"}}),
            root: directory.path().to_owned(),
            recorded: false,
        };
        grants
            .record(&SessionId::new("s").unwrap(), "quiet")
            .unwrap();
        assert_eq!(
            std::fs::read_to_string(directory.path().join("s.json")).unwrap(),
            r#"{"hostGrants":{"git":{"commit":true,"push":false,"repository":"/r"}},"sessionId":"s"}"#
        );
        assert_eq!(
            sorted(json!({"type":"host_grants", "hostGrants": grants.grants})),
            r#"{"hostGrants":{"git":{"commit":true,"push":false,"repository":"/r"}},"type":"host_grants"}"#
        );
    }
}
