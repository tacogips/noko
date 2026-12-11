//! Host-confined file uploads for the X OpenAPI mutations.

use bytes::Bytes;
use noko_fsafe::Root;
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body};
use noko_plugin_x_core::error::XErrorCode;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    path::{Component, Path},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

const MAX_BYTES: u64 = 512 * 1024 * 1024;

/// A file pinned to the descriptor admitted during attachment preflight.
pub struct PinnedAttachment {
    /// Reader limited to the size observed at admission.
    pub reader: Box<dyn std::io::Read + Send>,
    /// Size observed at admission.
    pub size: u64,
}

/// Attachment arguments validated before upload.
#[derive(Debug, Clone)]
pub struct AttachmentInput {
    /// One of `image`, `gif`, or `video`.
    pub kind: String,
    /// Absolute path admitted by the host.
    pub file_path: String,
    /// Optional alternative text for image or GIF media.
    pub alt_text: Option<String>,
}

/// Open all attachment paths before making any provider request.
///
/// Reject repeated device/inode identities, including hard-link aliases.
pub fn preflight_attachments(
    attachments: &[AttachmentInput],
    roots_json: Option<&str>,
) -> Result<Vec<PinnedAttachment>, XErrorCode> {
    if attachments.is_empty() || attachments.len() > 4 {
        return Err(XErrorCode::ValidationError);
    }
    for item in attachments {
        let ext = Path::new(&item.file_path)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let valid = match item.kind.as_str() {
            "image" => matches!(ext.as_str(), "jpg" | "jpeg" | "png" | "webp"),
            "gif" => attachments.len() == 1 && ext == "gif",
            "video" => attachments.len() == 1 && matches!(ext.as_str(), "mp4" | "mov" | "webm"),
            _ => false,
        };
        if !valid
            || item.file_path.trim().is_empty()
            || item.alt_text.as_ref().is_some_and(|text| {
                item.kind == "video" || text.trim().is_empty() || text.chars().count() > 1000
            })
        {
            return Err(XErrorCode::ValidationError);
        }
    }
    let roots: Vec<String> = serde_json::from_str(roots_json.ok_or(XErrorCode::ValidationError)?)
        .map_err(|_| XErrorCode::ValidationError)?;
    if roots.iter().any(|root| !valid_absolute(Path::new(root))) {
        return Err(XErrorCode::ValidationError);
    }
    let mut identities = Vec::with_capacity(attachments.len());
    let mut pinned_files = Vec::with_capacity(attachments.len());
    for item in attachments {
        let path = Path::new(&item.file_path);
        if !valid_absolute(path) {
            return Err(XErrorCode::ValidationError);
        }
        let (root, relative) = roots
            .iter()
            .find_map(|root| path.strip_prefix(root).ok().map(|rel| (root, rel)))
            .ok_or(XErrorCode::ValidationError)?;
        let relative = relative.to_str().ok_or(XErrorCode::ValidationError)?;
        let root =
            Root::open(Path::new(root), true, None).map_err(|_| XErrorCode::ValidationError)?;
        let limit = match item.kind.as_str() {
            "image" => 5_000_000,
            "gif" => 15_000_000,
            "video" => 512_000_000,
            _ => return Err(XErrorCode::ValidationError),
        };
        let (reader, identity, size) = root
            .open_bounded_reader(relative, limit)
            .map_err(|_| XErrorCode::ValidationError)?;
        if size == 0 || identities.contains(&identity) {
            return Err(XErrorCode::ValidationError);
        }
        identities.push(identity);
        pinned_files.push(PinnedAttachment { reader, size });
    }
    Ok(pinned_files)
}

fn valid_absolute(path: &Path) -> bool {
    path.is_absolute()
        && !path.components().any(|part| {
            matches!(
                part,
                Component::ParentDir | Component::CurDir | Component::Prefix(_)
            )
        })
}

/// A validated file upload mutation.
#[derive(Debug)]
pub struct MediaMutation {
    path: String,
    file_path: String,
    media_type: String,
    fields: Vec<(&'static str, String)>,
}

/// Whether the operation is an OpenAPI multipart upload.
#[must_use]
pub fn supports(field: &str) -> bool {
    matches!(
        field,
        "uploadMedia" | "appendMediaUpload" | "appendChatMediaUpload"
    )
}

fn string(
    args: &mut BTreeMap<String, Value>,
    name: &str,
    required: bool,
) -> Result<Option<String>, XErrorCode> {
    match args.remove(name) {
        Some(Value::String(v)) if !v.trim().is_empty() && !v.chars().any(char::is_control) => {
            Ok(Some(v))
        }
        None | Some(Value::Null) if !required => Ok(None),
        _ => Err(XErrorCode::ValidationError),
    }
}

fn required(args: &mut BTreeMap<String, Value>, name: &str) -> Result<String, XErrorCode> {
    string(args, name, true)?.ok_or(XErrorCode::ValidationError)
}

fn escaped_id(id: &str) -> Result<String, XErrorCode> {
    if id == "." || id == ".." {
        return Err(XErrorCode::ValidationError);
    }
    let mut result = String::new();
    for byte in id.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
            result.push(char::from(byte));
        } else {
            use std::fmt::Write;
            write!(result, "%{byte:02X}").map_err(|_| XErrorCode::InternalError)?;
        }
    }
    Ok(result)
}

fn inferred_type(path: &str) -> &'static str {
    match Path::new(path)
        .extension()
        .and_then(|v| v.to_str())
        .unwrap_or("")
        .to_ascii_lowercase()
        .as_str()
    {
        "png" => "image/png",
        "jpg" | "jpeg" | "pjpeg" => "image/jpeg",
        "webp" => "image/webp",
        "bmp" => "image/bmp",
        "tif" | "tiff" => "image/tiff",
        "srt" => "text/srt",
        "vtt" => "text/vtt",
        _ => "application/octet-stream",
    }
}

impl MediaMutation {
    /// Parse the operation's exact arguments before accessing a file or provider.
    pub fn new(field: &str, mut args: BTreeMap<String, Value>) -> Result<Self, XErrorCode> {
        let file_path = required(&mut args, "filePath")?;
        let mut fields = Vec::new();
        let path = match field {
            "uploadMedia" => {
                fields.push(("media_category", required(&mut args, "mediaCategory")?));
                if let Some(v) = string(&mut args, "mediaType", false)? {
                    fields.push(("media_type", v));
                }
                if let Some(value) = args.remove("shared")
                    && !value.is_null()
                {
                    fields.push((
                        "shared",
                        value
                            .as_bool()
                            .ok_or(XErrorCode::ValidationError)?
                            .to_string(),
                    ));
                }
                if let Some(value) = args.remove("additionalOwners")
                    && !value.is_null()
                {
                    let values = value.as_array().ok_or(XErrorCode::ValidationError)?;
                    if values.len() > 100 {
                        return Err(XErrorCode::ValidationError);
                    }
                    let owners = values
                        .iter()
                        .map(|v| {
                            v.as_str()
                                .filter(|s| {
                                    !s.trim().is_empty() && !s.chars().any(char::is_control)
                                })
                                .ok_or(XErrorCode::ValidationError)
                        })
                        .collect::<Result<Vec<_>, _>>()?;
                    fields.push(("additional_owners", owners.join(",")));
                }
                "/2/media/upload".into()
            }
            "appendMediaUpload" | "appendChatMediaUpload" => {
                let id_name = if field == "appendMediaUpload" {
                    "mediaId"
                } else {
                    "id"
                };
                let id = escaped_id(&required(&mut args, id_name)?)?;
                if field == "appendChatMediaUpload" {
                    fields.push(("conversation_id", required(&mut args, "conversationId")?));
                    fields.push(("media_hash_key", required(&mut args, "mediaHashKey")?));
                }
                let index = args
                    .remove("segmentIndex")
                    .and_then(|v| v.as_u64())
                    .filter(|v| *v <= i64::MAX as u64)
                    .ok_or(XErrorCode::ValidationError)?;
                fields.push(("segment_index", index.to_string()));
                if field == "appendMediaUpload" {
                    format!("/2/media/upload/{id}/append")
                } else {
                    format!("/2/chat/media/upload/{id}/append")
                }
            }
            _ => return Err(XErrorCode::ValidationError),
        };
        if !args.is_empty() {
            return Err(XErrorCode::ValidationError);
        }
        let media_type = fields
            .iter()
            .find(|(key, _)| *key == "media_type")
            .map(|(_, value)| value.clone())
            .unwrap_or_else(|| inferred_type(&file_path).into());
        Ok(Self {
            path,
            file_path,
            media_type,
            fields,
        })
    }

    /// Read the admitted input and perform exactly one authenticated provider request.
    pub async fn execute(
        &self,
        roots_json: Option<&str>,
        base_url: &str,
        bearer_token: &str,
        timeout: Duration,
    ) -> Result<Value, XErrorCode> {
        let bytes = read_admitted(&self.file_path, roots_json)?;
        let base =
            noko_httpx::validate_endpoint(base_url).map_err(|_| XErrorCode::ValidationError)?;
        let host = base.host_str().ok_or(XErrorCode::ValidationError)?;
        if !((base.scheme() == "https" && host == "api.x.com" && base.port().is_none())
            || (base.scheme() == "http" && crate::is_loopback_origin(&base)))
            || !base.username().is_empty()
            || base.password().is_some()
            || base.query().is_some()
            || base.fragment().is_some()
            || bearer_token.is_empty()
            || timeout.is_zero()
        {
            return Err(XErrorCode::ValidationError);
        }
        let url = base
            .join(&self.path)
            .map_err(|_| XErrorCode::ValidationError)?;
        let boundary = format!("noko-{}", uuid::Uuid::new_v4().simple());
        if bytes
            .windows(boundary.len())
            .any(|window| window == boundary.as_bytes())
            || self.fields.iter().any(|(_, v)| v.contains(&boundary))
        {
            return Err(XErrorCode::ValidationError);
        }
        let mut body = Vec::new();
        for (name, value) in &self.fields {
            body.extend_from_slice(format!("--{boundary}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n").as_bytes());
        }
        let filename = Path::new(&self.file_path)
            .file_name()
            .and_then(|name| name.to_str())
            .ok_or(XErrorCode::ValidationError)?;
        if filename.is_empty()
            || filename
                .chars()
                .any(|c| c.is_control() || matches!(c, '"' | '\\'))
        {
            return Err(XErrorCode::ValidationError);
        }
        body.extend_from_slice(format!("--{boundary}\r\nContent-Disposition: form-data; name=\"media\"; filename=\"{filename}\"\r\nContent-Type: {}\r\n\r\n", self.media_type).as_bytes());
        body.extend_from_slice(&bytes);
        body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
        let request = http::Request::builder()
            .method("POST")
            .uri(url.as_str())
            .header(
                http::header::AUTHORIZATION,
                format!("Bearer {bearer_token}"),
            )
            .header(
                http::header::CONTENT_TYPE,
                format!("multipart/form-data; boundary={boundary}"),
            )
            .body(Bytes::from(body))
            .map_err(|_| XErrorCode::ValidationError)?;
        let client = HttpxClient::new(ClientOptions {
            timeout: Some(timeout),
            header_timeout: Some(timeout),
            redirect: RedirectPolicy::RefuseRedirects,
            ..ClientOptions::default()
        });
        let operation = async {
            let response = client
                .execute(request, &CancellationToken::new())
                .await
                .map_err(|_| XErrorCode::NetworkFailure)?;
            if !response.status().is_success() {
                return Err(match response.status().as_u16() {
                    401 => XErrorCode::AuthInvalid,
                    403 => XErrorCode::PermissionDenied,
                    404 => XErrorCode::ResourceNotFound,
                    409 => XErrorCode::Conflict,
                    429 => XErrorCode::RateLimited,
                    _ => XErrorCode::UpstreamFailure,
                });
            }
            let body = read_body(response, 1024 * 1024)
                .await
                .map_err(|_| XErrorCode::UpstreamFailure)?;
            let payload: Value = if body.is_empty() {
                json!({})
            } else {
                serde_json::from_slice(&body).map_err(|_| XErrorCode::UpstreamFailure)?
            };
            Ok(json!({"ok":true,"payload":payload}))
        };
        tokio::time::timeout(timeout, operation)
            .await
            .map_err(|_| XErrorCode::NetworkFailure)?
    }
}

fn read_admitted(path: &str, roots_json: Option<&str>) -> Result<Vec<u8>, XErrorCode> {
    let roots: Vec<String> = serde_json::from_str(roots_json.ok_or(XErrorCode::ValidationError)?)
        .map_err(|_| XErrorCode::ValidationError)?;
    let path = Path::new(path);
    if !path.is_absolute()
        || path.components().any(|part| {
            matches!(
                part,
                Component::ParentDir | Component::CurDir | Component::Prefix(_)
            )
        })
    {
        return Err(XErrorCode::ValidationError);
    }
    for root in roots {
        let root = Path::new(&root);
        if !root.is_absolute()
            || root.components().any(|part| {
                matches!(
                    part,
                    Component::ParentDir | Component::CurDir | Component::Prefix(_)
                )
            })
        {
            return Err(XErrorCode::ValidationError);
        }
        let Ok(relative) = path.strip_prefix(root) else {
            continue;
        };
        let relative = relative.to_str().ok_or(XErrorCode::ValidationError)?;
        let pinned = Root::open(root, true, None).map_err(|_| XErrorCode::ValidationError)?;
        let (reader, _, size) = pinned
            .open_bounded_reader(relative, MAX_BYTES)
            .map_err(|_| XErrorCode::ValidationError)?;
        let bytes = crate::upload::read_bounded(reader, size, MAX_BYTES)
            .map_err(|_| XErrorCode::ValidationError)?;
        return if bytes.is_empty() {
            Err(XErrorCode::ValidationError)
        } else {
            Ok(bytes)
        };
    }
    Err(XErrorCode::ValidationError)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn preflight_rejects_duplicate_file_identities_and_pins_open_files() {
        use std::io::Read;

        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let file = root.join("image.png");
        let alias = root.join("alias.png");
        std::fs::write(&file, b"first").unwrap();
        std::fs::hard_link(&file, &alias).unwrap();
        let roots = serde_json::to_string(&[root.to_str().unwrap()]).unwrap();
        let attachments: Vec<_> = [&file, &alias]
            .into_iter()
            .map(|path| AttachmentInput {
                kind: "image".into(),
                file_path: path.to_str().unwrap().into(),
                alt_text: None,
            })
            .collect();
        assert!(preflight_attachments(&attachments, Some(&roots)).is_err());
        let mut pinned = preflight_attachments(&attachments[..1], Some(&roots)).unwrap();
        std::fs::rename(&file, root.join("old.png")).unwrap();
        std::fs::write(&file, b"replacement").unwrap();
        let mut bytes = Vec::new();
        pinned[0].reader.read_to_end(&mut bytes).unwrap();
        assert_eq!(bytes, b"first");
    }
    #[test]
    fn preflight_rejects_invalid_or_unavailable_attachments() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let file = root.join("image.png");
        std::fs::write(&file, b"image").unwrap();
        let roots = serde_json::to_string(&[root.to_str().unwrap()]).unwrap();
        let item = AttachmentInput {
            kind: "image".into(),
            file_path: file.to_str().unwrap().into(),
            alt_text: None,
        };
        let mut missing = item.clone();
        missing.file_path = root.join("missing.png").to_str().unwrap().into();
        assert!(preflight_attachments(&[item.clone(), missing], Some(&roots)).is_err());
        let mut bad = item.clone();
        bad.kind = "gif".into();
        assert!(preflight_attachments(&[bad], Some(&roots)).is_err());
        let mut bad = item.clone();
        bad.alt_text = Some(" ".into());
        assert!(preflight_attachments(&[bad], Some(&roots)).is_err());
        let mut bad = item.clone();
        bad.kind = "video".into();
        bad.file_path = root.join("video.mp4").to_str().unwrap().into();
        assert!(preflight_attachments(&[item.clone(), bad], Some(&roots)).is_err());
        let oversized = std::fs::File::create(&file).unwrap();
        oversized.set_len(5_000_001).unwrap();
        assert!(preflight_attachments(&[item], Some(&roots)).is_err());
        #[cfg(unix)]
        {
            let link = root.join("link.png");
            std::os::unix::fs::symlink(&file, &link).unwrap();
            let linked = AttachmentInput {
                kind: "image".into(),
                file_path: link.to_str().unwrap().into(),
                alt_text: None,
            };
            assert!(preflight_attachments(&[linked], Some(&roots)).is_err());
        }
    }
    #[test]
    fn admitted_root_requires_real_nonempty_files_and_rejects_traversal() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let file = root.join("sample.png");
        std::fs::write(&file, b"synthetic").unwrap();
        let roots = serde_json::to_string(&[root.to_str().unwrap()]).unwrap();
        assert_eq!(
            read_admitted(file.to_str().unwrap(), Some(&roots)).unwrap(),
            b"synthetic"
        );
        assert!(read_admitted(file.to_str().unwrap(), None).is_err());
        assert!(read_admitted(root.join("../other").to_str().unwrap(), Some(&roots)).is_err());
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(&file, root.join("link")).unwrap();
            assert!(read_admitted(root.join("link").to_str().unwrap(), Some(&roots)).is_err());
        }
    }
    #[test]
    fn validates_upload_fields_before_execution() {
        let mut args = BTreeMap::new();
        args.insert("filePath".into(), json!("/some/file.png"));
        args.insert("mediaCategory".into(), json!("tweet_image"));
        assert!(MediaMutation::new("uploadMedia", args.clone()).is_ok());
        args.insert("unknown".into(), json!(true));
        assert!(MediaMutation::new("uploadMedia", args).is_err());
    }
}

#[cfg(test)]
#[path = "media_wire_tests.rs"]
mod wire_tests;
