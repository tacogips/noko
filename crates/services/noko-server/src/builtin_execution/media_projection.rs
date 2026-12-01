//! Projection of host-admitted media references.
use super::media::{MediaArtifactReference, verify_batch_reference, verify_reference};
use noko_session::{Attachment, AttachmentProjector, ProjectedAttachment, ProjectionError};
use std::{path::PathBuf, sync::Arc};

pub(super) struct MediaArtifactProjector {
    pub root: PathBuf,
    pub pinned_root: Arc<noko_fsafe::Root>,
    pub max_input_bytes: u64,
    pub references: Vec<serde_json::Value>,
}

impl AttachmentProjector for MediaArtifactProjector {
    fn project(&self, attachment: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        if !self.references.contains(&attachment.value) {
            return Err(ProjectionError::InvalidAttachment);
        }
        let reference: MediaArtifactReference = serde_json::from_value(attachment.value.clone())
            .map_err(|_| ProjectionError::InvalidAttachment)?;
        if !verify_reference(&self.root, &self.pinned_root, &reference)
            && !verify_batch_reference(&self.root, &self.pinned_root, &reference)
            && !verify_input(
                &self.root,
                &self.pinned_root,
                &reference,
                self.max_input_bytes,
            )
        {
            return Err(ProjectionError::InvalidAttachment);
        }
        Ok(ProjectedAttachment {
            value: attachment.value.clone(),
        })
    }
}

fn verify_input(
    root_path: &std::path::Path,
    root: &noko_fsafe::Root,
    reference: &MediaArtifactReference,
    max_input_bytes: u64,
) -> bool {
    use std::io::Read;
    if reference.role == "speech"
        || reference.file_path.parent() != Some(root_path)
        || reference.byte_length == 0
        || reference.byte_length > max_input_bytes
        || root_path.canonicalize().ok().as_deref() != Some(root_path)
        || !noko_fsafe::Root::open(root_path, true, None)
            .is_ok_and(|r| r.identity() == root.identity())
    {
        return false;
    }
    let Some(name) = reference.file_path.file_name().and_then(|s| s.to_str()) else {
        return false;
    };
    let Ok((mut input, _, size)) = root.open_bounded_reader(name, max_input_bytes) else {
        return false;
    };
    if size != reference.byte_length {
        return false;
    }
    let mut hash = ring::digest::Context::new(&ring::digest::SHA256);
    let mut buffer = [0u8; 65536];
    let mut total = 0u64;
    loop {
        let Ok(n) = input.read(&mut buffer) else {
            return false;
        };
        if n == 0 {
            break;
        }
        total += n as u64;
        if total > size {
            return false;
        }
        hash.update(&buffer[..n]);
    }
    let digest: String = hash
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    total == size && digest == reference.sha256
}

/// Routes admitted media through custody and retains ordinary speech validation.
pub(super) struct SpeechWithMedia {
    pub speech: super::speech::SpeechArtifactProjector,
    pub media: MediaArtifactProjector,
}
impl AttachmentProjector for SpeechWithMedia {
    fn project(&self, attachment: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        self.media
            .project(attachment)
            .or_else(|_| self.speech.project(attachment))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn only_host_admitted_untampered_references_are_projected() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let pinned_root = Arc::new(noko_fsafe::Root::open(&root, true, None).unwrap());
        let bytes = b"ID3synthetic";
        let hash: String = ring::digest::digest(&ring::digest::SHA256, bytes)
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        let reference = json!({"filePath":root.join("audio.mp3"),"mimeType":"audio/mpeg",
            "byteLength":bytes.len(),"sha256":hash,"format":"mp3","role":"speech",
            "fingerprint":"a".repeat(64)});
        std::fs::write(root.join("audio.mp3"), bytes).unwrap();
        std::fs::write(
            root.join("audio.mp3.manifest"),
            serde_json::to_vec(&reference).unwrap(),
        )
        .unwrap();
        let projector = MediaArtifactProjector {
            root: root.clone(),
            pinned_root,
            max_input_bytes: 25_000_000,
            references: vec![reference.clone()],
        };
        let attachment = Attachment {
            value: reference.clone(),
        };
        let projector = SpeechWithMedia {
            speech: super::super::speech::SpeechArtifactProjector {
                artifact_roots: vec![root.clone()],
            },
            media: projector,
        };
        assert!(projector.project(&attachment).is_ok());
        let ordinary = Attachment {
            value: json!({"filePath": root.join("audio.mp3"), "mimeType": "audio/mpeg"}),
        };
        assert!(projector.project(&ordinary).is_ok());
        let mut forged = reference;
        forged["fingerprint"] = json!("b".repeat(64));
        assert!(projector.project(&Attachment { value: forged }).is_err());
        std::fs::write(root.join("audio.mp3"), b"ID3tampered").unwrap();
        assert!(projector.project(&attachment).is_err());
    }
}
