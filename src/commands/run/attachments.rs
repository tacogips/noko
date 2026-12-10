//! Host-owned custody and rehydration of explicitly node-bound media inputs.
use noko_server::builtin_execution::MediaArtifactReference;
use noko_workflow::model::NodeId;
use std::{
    collections::BTreeMap,
    path::{Component, Path, PathBuf},
};

type Bindings = BTreeMap<NodeId, Vec<MediaArtifactReference>>;

pub(crate) fn stage(
    inputs: &[String],
    cwd: &Path,
    artifact_root: &Path,
) -> Result<Bindings, String> {
    if inputs.is_empty() {
        return Ok(Bindings::new());
    }
    let target = artifact_root.join("media");
    noko_fsafe::ensure_private_dir(&target, &Default::default()).map_err(|e| e.to_string())?;
    let target = target.canonicalize().map_err(|e| e.to_string())?;
    let pinned = noko_fsafe::Root::open(&target, true, None).map_err(|e| e.to_string())?;
    let mut result = Bindings::new();
    for input in inputs {
        let (node, spec) = input
            .split_once('=')
            .ok_or("--attach requires NODE=PATH[:ROLE]")?;
        let node = NodeId::new(node).map_err(|e| e.to_string())?;
        let (path, role) = spec.rsplit_once(':').unwrap_or((spec, "input"));
        if role.is_empty() || role == "speech" {
            return Err("invalid attachment role".into());
        }
        let path = PathBuf::from(path);
        if path.as_os_str().is_empty()
            || path.components().any(|c| {
                matches!(
                    c,
                    Component::ParentDir | Component::CurDir | Component::Prefix(_)
                )
            })
        {
            return Err("invalid attachment path".into());
        }
        let relative = !path.is_absolute();
        let path = if relative { cwd.join(path) } else { path };
        let parent = path
            .parent()
            .ok_or("invalid attachment path")?
            .canonicalize()
            .map_err(|e| e.to_string())?;
        if relative && !parent.starts_with(cwd.canonicalize().map_err(|e| e.to_string())?) {
            return Err("attachment path escapes working directory".into());
        }
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or("invalid attachment path")?;
        let source = noko_fsafe::Root::open(&parent, true, None).map_err(|e| e.to_string())?;
        let bytes = source
            .read_file(name, 25_000_000)
            .map_err(|e| e.to_string())?;
        if bytes.is_empty() {
            return Err("empty attachment".into());
        }
        let digest: String = ring::digest::digest(&ring::digest::SHA256, &bytes)
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        let format = path
            .extension()
            .and_then(|x| x.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let mime = match format.as_str() {
            "mp4" => "video/mp4",
            "mov" => "video/quicktime",
            "wav" => "audio/wav",
            "mp3" => "audio/mpeg",
            "webm" => "video/webm",
            "mkv" => "video/x-matroska",
            _ => return Err("unsupported attachment format".into()),
        };
        let name = format!("input-{digest}.{format}");
        pinned
            .write_atomic(&name, &bytes, 0o600)
            .map_err(|e| e.to_string())?;
        result
            .entry(node)
            .or_default()
            .push(MediaArtifactReference {
                file_path: target.join(name),
                mime_type: mime.into(),
                byte_length: bytes.len() as u64,
                sha256: digest.clone(),
                format,
                role: role.into(),
                fingerprint: digest,
            });
    }
    Ok(result)
}

pub(super) fn recover(value: Option<&serde_json::Value>) -> Result<Bindings, String> {
    value
        .map(|v| {
            serde_json::from_value(v.clone())
                .map_err(|_| "invalid persisted attachment binding".into())
        })
        .transpose()
        .map(Option::unwrap_or_default)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stages_bounded_custody_and_rejects_path_escape() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let cwd = base.join("work");
        std::fs::create_dir(&cwd).unwrap();
        std::fs::write(cwd.join("input.mp4"), b"synthetic media").unwrap();
        let root = base.join("artifacts");
        let bindings = stage(&["video=input.mp4:source".into()], &cwd, &root).unwrap();
        let reference = &bindings[&NodeId::new("video").unwrap()][0];
        assert_eq!(
            std::fs::read(&reference.file_path).unwrap(),
            b"synthetic media"
        );
        assert_eq!(reference.role, "source");
        assert!(stage(&["video=../input.mp4".into()], &cwd, &root).is_err());
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(&base, cwd.join("escape")).unwrap();
            assert!(stage(&["video=escape/input.mp4".into()], &cwd, &root).is_err());
        }
        assert!(stage(&["input.mp4".into()], &cwd, &root).is_err());
    }
}
