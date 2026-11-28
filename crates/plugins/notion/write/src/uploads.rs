//! Confined local file upload orchestration.
use crate::confined_roots::{ConfinedRoots, PolicyBlocked};
use noko_plugin_notion_core::safe_filename;
use std::path::Path;

/// A local policy or provider failure during an upload.
#[derive(Debug)]
pub enum UploadError<E> {
    /// The file, name or declared type violates local policy.
    Policy,
    /// Provider creation or send failed.
    Provider(E),
}

impl<E> From<PolicyBlocked> for UploadError<E> {
    fn from(_: PolicyBlocked) -> Self {
        Self::Policy
    }
}

/// Metadata and provider result from a successful upload.
#[derive(Debug)]
pub struct Uploaded<T> {
    pub file_upload_id: String,
    pub filename: String,
    pub content_type: String,
    pub size_bytes: usize,
    pub sent: T,
}

fn image_type(data: &[u8]) -> Option<&'static str> {
    if data.starts_with(b"\x89PNG\r\n\x1a\n") {
        Some("image/png")
    } else if data.starts_with(b"\xff\xd8\xff") {
        Some("image/jpeg")
    } else if data.starts_with(b"GIF87a") || data.starts_with(b"GIF89a") {
        Some("image/gif")
    } else if data.len() >= 12 && &data[..4] == b"RIFF" && &data[8..12] == b"WEBP" {
        Some("image/webp")
    } else {
        None
    }
}

/// Optional upload metadata supplied by the caller.
pub struct UploadOptions<'a> {
    pub filename: Option<&'a str>,
    pub content_type: Option<&'a str>,
    pub kind: Option<&'a str>,
}

/// Read and validate the file before invoking either provider callback.
/// The callback receives `true` for an image upload and `false` for an attachment.
pub fn upload_local_file<E, T>(
    roots: &ConfinedRoots,
    path: &Path,
    options: UploadOptions<'_>,
    mut create: impl FnMut(bool, &str, &str) -> Result<String, E>,
    mut send: impl FnMut(bool, &str, &str, &str, &[u8]) -> Result<T, E>,
) -> Result<Uploaded<T>, UploadError<E>> {
    let filename = options
        .filename
        .or_else(|| path.file_name().and_then(|s| s.to_str()))
        .filter(|name| safe_filename(name))
        .ok_or(UploadError::Policy)?;
    let bytes = roots.read(path)?;
    let detected = image_type(&bytes);
    let content_type = options
        .content_type
        .unwrap_or(detected.unwrap_or("application/octet-stream"));
    let image = match options.kind {
        None => content_type.starts_with("image/"),
        Some("image") => true,
        Some("file") => false,
        Some(_) => return Err(UploadError::Policy),
    };
    if image && (!content_type.starts_with("image/") || detected != Some(content_type)) {
        return Err(UploadError::Policy);
    }
    let id = create(image, filename, content_type).map_err(UploadError::Provider)?;
    if uuid::Uuid::parse_str(&id).is_err() {
        return Err(UploadError::Policy);
    }
    let sent = send(image, &id, filename, content_type, &bytes).map_err(UploadError::Provider)?;
    Ok(Uploaded {
        file_upload_id: id,
        filename: filename.to_owned(),
        content_type: content_type.to_owned(),
        size_bytes: bytes.len(),
        sent,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_tool_kit::EnvMap;
    #[test]
    fn rejects_outside_path_before_provider_calls() {
        let work = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let path = outside.path().join("data");
        std::fs::write(&path, b"private").unwrap();
        let mut env = EnvMap::new();
        env.insert(
            "NOKO_WORKFLOW_WORKING_DIR".into(),
            work.path().to_string_lossy().into_owned(),
        );
        let roots = ConfinedRoots::from_env(&env, &[]).unwrap();
        let result = upload_local_file::<(), ()>(
            &roots,
            &path,
            UploadOptions {
                filename: None,
                content_type: None,
                kind: None,
            },
            |_, _, _| panic!("unexpected create"),
            |_, _, _, _, _| panic!("unexpected send"),
        );
        assert!(matches!(result, Err(UploadError::Policy)));
    }
}
