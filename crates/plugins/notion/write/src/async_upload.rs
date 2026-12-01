//! Asynchronous upload of host-authorized local files.
use crate::confined_roots::ConfinedRoots;
use crate::dispatch::{Destination, DispatchError, execute_mutation_with, execute_request_with};
use crate::uploads::{UploadOptions, Uploaded};
use bytes::Bytes;
use http::{Request, header};
use noko_httpx::Outcome;
use noko_plugin_notion_core::{BASE_URL, NOTION_VERSION, safe_filename};
use serde_json::{Value, json};
use std::path::Path;
use tokio_util::sync::CancellationToken;

/// Upload failure; remote mutations are never automatically repeated.
#[derive(Debug)]
pub enum UploadWorkflowError {
    Policy,
    Provider(DispatchError),
    InvalidResponse,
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

/// Upload a local file after enforcing the host root boundary.
pub async fn upload_local_file_async(
    roots: &ConfinedRoots,
    path: &Path,
    options: UploadOptions<'_>,
    token: &str,
    cancel: &CancellationToken,
) -> Result<Uploaded<Value>, UploadWorkflowError> {
    upload_with(roots, path, options, token, cancel, &Destination::default()).await
}

pub(crate) async fn upload_with(
    roots: &ConfinedRoots,
    path: &Path,
    options: UploadOptions<'_>,
    token: &str,
    cancel: &CancellationToken,
    destination: &Destination,
) -> Result<Uploaded<Value>, UploadWorkflowError> {
    let filename = options
        .filename
        .or_else(|| path.file_name().and_then(|s| s.to_str()))
        .filter(|s| safe_filename(s))
        .ok_or(UploadWorkflowError::Policy)?;
    let bytes = roots.read(path).map_err(|_| UploadWorkflowError::Policy)?;
    let detected = image_type(&bytes);
    let content_type = options
        .content_type
        .unwrap_or(detected.unwrap_or("application/octet-stream"));
    if content_type.is_empty()
        || !content_type
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"!#$&^_.+-/".contains(&b))
    {
        return Err(UploadWorkflowError::Policy);
    }
    let image = match options.kind {
        None => content_type.starts_with("image/"),
        Some("image") => true,
        Some("file") => false,
        _ => return Err(UploadWorkflowError::Policy),
    };
    if image && detected != Some(content_type) {
        return Err(UploadWorkflowError::Policy);
    }
    let create_args =
        json!({"mode":"single_part", "filename":filename, "content_type":content_type});
    let created = execute_mutation_with(
        if image {
            "createFileUpload"
        } else {
            "createAttachmentUpload"
        },
        create_args.as_object().ok_or(UploadWorkflowError::Policy)?,
        token,
        cancel,
        destination,
    )
    .await
    .map_err(UploadWorkflowError::Provider)?;
    let id = created
        .get("id")
        .and_then(Value::as_str)
        .ok_or(UploadWorkflowError::InvalidResponse)?;
    uuid::Uuid::parse_str(id).map_err(|_| UploadWorkflowError::InvalidResponse)?;
    if created.get("status").and_then(Value::as_str) != Some("pending") {
        return Err(UploadWorkflowError::InvalidResponse);
    }
    let boundary = format!("noko{}", uuid::Uuid::new_v4().simple());
    let escaped_name = filename.replace('"', "\\\"");
    let prefix = format!(
        "--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{escaped_name}\"\r\nContent-Type: {content_type}\r\n\r\n"
    );
    let suffix = format!("\r\n--{boundary}--\r\n");
    let mut multipart = Vec::with_capacity(prefix.len() + bytes.len() + suffix.len());
    multipart.extend_from_slice(prefix.as_bytes());
    multipart.extend_from_slice(&bytes);
    multipart.extend_from_slice(suffix.as_bytes());
    let url = format!("{BASE_URL}file_uploads/{id}/send");
    let request = Request::post(url)
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .header(
            header::CONTENT_TYPE,
            format!("multipart/form-data; boundary={boundary}"),
        )
        .header("Notion-Version", NOTION_VERSION)
        .body(Bytes::from(multipart))
        .map_err(|_| {
            UploadWorkflowError::Provider(DispatchError {
                message: "invalid upload request".into(),
                outcome: Outcome::NotDispatched,
                retryable: false,
                retry_after: None,
            })
        })?;
    let sent = execute_request_with(request, cancel, destination)
        .await
        .map_err(UploadWorkflowError::Provider)?;
    if sent.get("status").and_then(Value::as_str) != Some("uploaded")
        || sent.get("id").and_then(Value::as_str) != Some(id)
    {
        return Err(UploadWorkflowError::InvalidResponse);
    }
    Ok(Uploaded {
        file_upload_id: id.to_owned(),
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
    #[tokio::test]
    async fn outside_root_is_rejected_before_network() {
        let work = tempfile::tempdir().unwrap();
        let other = tempfile::tempdir().unwrap();
        let file = other.path().join("file");
        std::fs::write(&file, b"data").unwrap();
        let mut env = EnvMap::new();
        env.insert(
            "NOKO_WORKFLOW_WORKING_DIR".into(),
            work.path().to_string_lossy().into_owned(),
        );
        let roots = ConfinedRoots::from_env(&env, &[]).unwrap();
        let result = upload_local_file_async(
            &roots,
            &file,
            UploadOptions {
                filename: None,
                content_type: None,
                kind: None,
            },
            "token",
            &CancellationToken::new(),
        )
        .await;
        assert!(matches!(result, Err(UploadWorkflowError::Policy)));
    }
}
