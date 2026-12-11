//! Bundle files of a container command node (ruling D-P11-BUNDLE-CMD).
//!
//! The bundle loader reads the files while the bundle is admitted and records
//! them, with their digest, in the node payload. The container launcher copies
//! exactly these bytes to [`GUEST_BUNDLE_ROOT`], so a node never names a host
//! path. An authored value grants nothing: it can only put the author's own
//! bytes into the author's own container.

use std::collections::BTreeSet;

use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use thiserror::Error;

/// The fixed, read-only directory that holds the bundle inside the container.
pub const GUEST_BUNDLE_ROOT: &str = "/noko/bundle";
/// Reserved node payload key written by the bundle loader.
pub const GUEST_BUNDLE_KEY: &str = "$nokoBundle";
/// The most files one node may deliver.
pub const MAX_BUNDLE_FILES: usize = 128;
/// The most bytes one node may deliver.
pub const MAX_BUNDLE_BYTES: usize = 2 * 1024 * 1024;
const MAX_PATH_BYTES: usize = 240;
const MAX_NAME_BYTES: usize = 100;

/// A bundle that cannot be admitted or delivered.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum GuestBundleError {
    #[error("bundle file path '{0}' cannot be delivered into a container")]
    Path(String),
    #[error(
        "bundle files exceed the delivery limit of {MAX_BUNDLE_FILES} files and \
         {MAX_BUNDLE_BYTES} bytes"
    )]
    Limit,
    #[error("bundle files do not match the digest of the admitted bundle")]
    Digest,
    #[error("malformed bundle record")]
    Malformed,
}

/// One regular file, relative to the bundle root.
#[derive(Clone, PartialEq, Eq)]
pub struct BundleFile {
    pub path: String,
    pub executable: bool,
    pub bytes: Vec<u8>,
}

impl std::fmt::Debug for BundleFile {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("BundleFile")
            .field("path", &self.path)
            .field("executable", &self.executable)
            .field("length", &self.bytes.len())
            .finish()
    }
}

/// The admitted files of one node, ordered by path.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GuestBundle {
    files: Vec<BundleFile>,
    digest: String,
}

/// Whether `path` is a relative path that can be written to an archive.
fn deliverable(path: &str) -> bool {
    !path.is_empty()
        && path.len() <= MAX_PATH_BYTES
        && !path.chars().any(char::is_control)
        && path.split('/').all(|part| {
            !part.is_empty() && part != "." && part != ".." && part.len() <= MAX_NAME_BYTES
        })
}

impl GuestBundle {
    /// Admit `files` and compute their digest.
    pub fn new(mut files: Vec<BundleFile>) -> Result<Self, GuestBundleError> {
        if files.len() > MAX_BUNDLE_FILES
            || files.iter().map(|file| file.bytes.len()).sum::<usize>() > MAX_BUNDLE_BYTES
        {
            return Err(GuestBundleError::Limit);
        }
        files.sort_by(|a, b| a.path.cmp(&b.path));
        let mut seen = BTreeSet::new();
        for file in &files {
            if !deliverable(&file.path) || !seen.insert(file.path.as_str()) {
                return Err(GuestBundleError::Path(file.path.clone()));
            }
        }
        let digest = digest(&files);
        Ok(Self { files, digest })
    }

    #[must_use]
    pub fn files(&self) -> &[BundleFile] {
        &self.files
    }

    /// `sha256:` over every path, mode and content.
    #[must_use]
    pub fn digest(&self) -> &str {
        &self.digest
    }

    #[must_use]
    pub fn file(&self, path: &str) -> Option<&BundleFile> {
        self.files.iter().find(|file| file.path == path)
    }

    /// The payload record stored under [`GUEST_BUNDLE_KEY`].
    #[must_use]
    pub fn to_value(&self) -> Value {
        let files: Vec<Value> = self
            .files
            .iter()
            .map(|file| {
                json!({
                    "path": file.path,
                    "executable": file.executable,
                    "data": STANDARD.encode(&file.bytes),
                })
            })
            .collect();
        json!({"digest": self.digest, "files": files})
    }

    /// Read and verify the record of a node payload, if it has one.
    pub fn from_payload(payload: &Value) -> Result<Option<Self>, GuestBundleError> {
        let Some(record) = payload.get(GUEST_BUNDLE_KEY) else {
            return Ok(None);
        };
        let malformed = || GuestBundleError::Malformed;
        let admitted = record
            .get("digest")
            .and_then(Value::as_str)
            .ok_or_else(malformed)?;
        let entries = record
            .get("files")
            .and_then(Value::as_array)
            .ok_or_else(malformed)?;
        if entries.len() > MAX_BUNDLE_FILES {
            return Err(GuestBundleError::Limit);
        }
        let mut files = Vec::with_capacity(entries.len());
        let mut encoded = 0_usize;
        for entry in entries {
            let text = |key: &str| entry.get(key).and_then(Value::as_str).ok_or_else(malformed);
            let data = text("data")?;
            encoded = encoded.saturating_add(data.len());
            if encoded > MAX_BUNDLE_BYTES * 2 {
                return Err(GuestBundleError::Limit);
            }
            files.push(BundleFile {
                path: text("path")?.to_owned(),
                executable: entry
                    .get("executable")
                    .and_then(Value::as_bool)
                    .ok_or_else(malformed)?,
                bytes: STANDARD.decode(data).map_err(|_| malformed())?,
            });
        }
        let bundle = Self::new(files)?;
        if bundle.digest != admitted {
            return Err(GuestBundleError::Digest);
        }
        Ok(Some(bundle))
    }
}

fn digest(files: &[BundleFile]) -> String {
    let mut context = ring::digest::Context::new(&ring::digest::SHA256);
    for file in files {
        context.update(&(file.path.len() as u64).to_be_bytes());
        context.update(file.path.as_bytes());
        context.update(&[u8::from(file.executable)]);
        context.update(&(file.bytes.len() as u64).to_be_bytes());
        context.update(&file.bytes);
    }
    let mut text = String::from("sha256:");
    for byte in context.finish().as_ref() {
        text.push_str(&format!("{byte:02x}"));
    }
    text
}

/// The bundle-relative part of a guest path below [`GUEST_BUNDLE_ROOT`].
#[must_use]
pub fn bundle_relative(path: &str) -> Option<&str> {
    let rest = path.strip_prefix(GUEST_BUNDLE_ROOT)?.strip_prefix('/')?;
    // The remainder reaches the container `--workdir`: refuse traversal,
    // empty segments, backslashes and control characters.
    if rest.is_empty()
        || rest.chars().any(|c| c.is_control() || c == '\\')
        || rest
            .split('/')
            .any(|seg| seg.is_empty() || seg == ".." || seg == ".")
    {
        return None;
    }
    Some(rest)
}

/// Whether a node value declares a command that runs in a container sandbox.
#[must_use]
pub fn is_container_command(payload: &Value) -> bool {
    ["nodeType", "kind"]
        .iter()
        .any(|key| payload.get(key).and_then(Value::as_str) == Some("command"))
        && payload.pointer("/sandbox/backend").and_then(Value::as_str) == Some("container")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bundle_relative_refuses_traversal_and_control_characters() {
        let root = GUEST_BUNDLE_ROOT;
        assert_eq!(bundle_relative(&format!("{root}/scripts")), Some("scripts"));
        assert_eq!(bundle_relative(&format!("{root}/a/b")), Some("a/b"));
        for bad in [
            "../x", "a/../b", "a//b", "a/./b", "a\nb", "a\u{7}b", "a\\b", "",
        ] {
            assert_eq!(bundle_relative(&format!("{root}/{bad}")), None, "{bad:?}");
        }
        assert_eq!(bundle_relative(root), None);
    }

    fn file(path: &str, bytes: &[u8]) -> BundleFile {
        BundleFile {
            path: path.into(),
            executable: true,
            bytes: bytes.to_vec(),
        }
    }

    #[test]
    fn a_record_round_trips_and_a_digest_mismatch_is_rejected() {
        let bundle = GuestBundle::new(vec![file("scripts/a.sh", b"echo a\n")]).unwrap();
        let mut payload = json!({ GUEST_BUNDLE_KEY: bundle.to_value() });
        assert_eq!(
            GuestBundle::from_payload(&payload).unwrap(),
            Some(bundle.clone())
        );
        payload[GUEST_BUNDLE_KEY]["files"][0]["data"] = json!(STANDARD.encode("echo b\n"));
        assert_eq!(
            GuestBundle::from_payload(&payload),
            Err(GuestBundleError::Digest)
        );
        payload[GUEST_BUNDLE_KEY] = bundle.to_value();
        payload[GUEST_BUNDLE_KEY]["files"][0]["executable"] = json!(false);
        assert_eq!(
            GuestBundle::from_payload(&payload),
            Err(GuestBundleError::Digest)
        );
        assert_eq!(GuestBundle::from_payload(&json!({})), Ok(None));
    }

    #[test]
    fn unsafe_paths_and_oversized_bundles_are_refused() {
        for path in ["", "/a", "../a", "a/../b", "a//b", "a/\n"] {
            assert!(GuestBundle::new(vec![file(path, b"")]).is_err(), "{path:?}");
        }
        let large = vec![0_u8; MAX_BUNDLE_BYTES + 1];
        assert_eq!(
            GuestBundle::new(vec![file("a", &large)]),
            Err(GuestBundleError::Limit)
        );
        assert!(GuestBundle::new(vec![file("a", b"1"), file("a", b"2")]).is_err());
    }
}
