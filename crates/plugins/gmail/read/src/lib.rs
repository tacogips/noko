#![forbid(unsafe_code)]

/// Confined attachment inspection primitives for the Gmail digest workflow.
pub mod digest {
    use std::path::{Component, Path};

    use noko_fsafe::{FsafeError, Root, split_leaf};
    use serde::Serialize;

    pub const MAX_ATTACHMENT_READ_BYTES: u64 = 15_000_000;
    const ANALYSIS_PREFIX_BYTES: usize = 256_000;

    /// OCR must be explicitly provided by the caller; no ambient configuration is read.
    pub trait PdfOcrClient {
        fn configured(&self) -> bool;
        fn recognize(&self, pdf: &[u8]) -> Result<String, String>;
    }

    /// The default client never transmits document contents.
    pub struct DisabledPdfOcrClient;
    impl PdfOcrClient for DisabledPdfOcrClient {
        fn configured(&self) -> bool {
            false
        }
        fn recognize(&self, _pdf: &[u8]) -> Result<String, String> {
            Err("PDF OCR is disabled".to_owned())
        }
    }

    #[derive(Debug, thiserror::Error)]
    pub enum InspectError {
        #[error("attachment path is outside the authorized root")]
        InvalidPath,
        #[error("attachment access failed")]
        File(#[from] FsafeError),
        #[error("PDF OCR failed")]
        Ocr,
    }

    #[derive(Debug, PartialEq, Eq, Serialize)]
    #[serde(rename_all = "camelCase")]
    pub struct Inspection {
        pub status: &'static str,
        pub content_category: &'static str,
        pub summary: Option<String>,
    }

    fn result(
        status: &'static str,
        content_category: &'static str,
        summary: Option<String>,
    ) -> Inspection {
        Inspection {
            status,
            content_category,
            summary,
        }
    }

    /// Open a root explicitly authorized by the workflow host or operator.
    pub struct AttachmentRoot {
        path: std::path::PathBuf,
        root: Root,
    }

    impl AttachmentRoot {
        pub fn open(authorized_root: &Path) -> Result<Self, InspectError> {
            if !authorized_root.is_absolute()
                || authorized_root
                    .components()
                    .any(|c| matches!(c, Component::ParentDir | Component::CurDir))
            {
                return Err(InspectError::InvalidPath);
            }
            Ok(Self {
                path: authorized_root.to_owned(),
                root: Root::open(authorized_root, true, None)?,
            })
        }

        fn parent_leaf(&self, path: &Path) -> Result<(Root, String), InspectError> {
            let relative = path
                .strip_prefix(&self.path)
                .map_err(|_| InspectError::InvalidPath)?;
            if relative
                .components()
                .any(|c| !matches!(c, Component::Normal(_)))
            {
                return Err(InspectError::InvalidPath);
            }
            let relative = relative.to_str().ok_or(InspectError::InvalidPath)?;
            let (parent, leaf) = split_leaf(relative).map_err(|_| InspectError::InvalidPath)?;
            Ok((self.root.open_dir(&parent)?, leaf))
        }

        /// Inspect an existing file relative to the pinned root.
        pub fn inspect(
            &self,
            path: Option<&Path>,
            filename: &str,
            mime_type: &str,
            ocr: &dyn PdfOcrClient,
        ) -> Result<Inspection, InspectError> {
            let Some(path) = path else {
                return Ok(result("skipped_no_download", "unknown", None));
            };
            let (parent, leaf) = self.parent_leaf(path)?;
            match kind(filename, mime_type) {
                Kind::Text => match parent.read_file(&leaf, MAX_ATTACHMENT_READ_BYTES) {
                    Ok(bytes) => Ok(text_inspection(&bytes)),
                    Err(FsafeError::TooLarge) => {
                        Ok(result("skipped_too_large", "text_attachment", None))
                    }
                    Err(error) => Err(error.into()),
                },
                Kind::Pdf => {
                    // A nonempty regular file returns TooLarge for the zero-byte probe.
                    match parent.read_file(&leaf, 0) {
                        Ok(_) | Err(FsafeError::TooLarge) => (),
                        Err(error) => return Err(error.into()),
                    }
                    if !ocr.configured() {
                        return Ok(result("skipped_missing_gemini_key", "pdf_attachment", None));
                    }
                    match parent.read_file(&leaf, MAX_ATTACHMENT_READ_BYTES) {
                        Ok(bytes) => pdf_inspection(&bytes, ocr),
                        Err(FsafeError::TooLarge) => {
                            Ok(result("skipped_too_large", "pdf_attachment", None))
                        }
                        Err(error) => Err(error.into()),
                    }
                }
                Kind::Binary => match parent.read_file(&leaf, 0) {
                    Ok(_) | Err(FsafeError::TooLarge) => {
                        Ok(result("metadata_only", "binary_attachment", None))
                    }
                    Err(error) => Err(error.into()),
                },
            }
        }

        /// Materialize downloaded bytes atomically and analyze the same in-memory bytes.
        pub fn materialize_and_inspect(
            &self,
            path: &Path,
            filename: &str,
            mime_type: &str,
            bytes: &[u8],
            ocr: &dyn PdfOcrClient,
        ) -> Result<Inspection, InspectError> {
            let (parent, leaf) = self.parent_leaf(path)?;
            if bytes.len() as u64 > MAX_ATTACHMENT_READ_BYTES {
                return Ok(match kind(filename, mime_type) {
                    Kind::Text => result("skipped_too_large", "text_attachment", None),
                    Kind::Pdf => result("skipped_too_large", "pdf_attachment", None),
                    Kind::Binary => result("metadata_only", "binary_attachment", None),
                });
            }
            parent.write_atomic(&leaf, bytes, 0o600)?;
            match kind(filename, mime_type) {
                Kind::Text => Ok(text_inspection(bytes)),
                Kind::Pdf if !ocr.configured() => {
                    Ok(result("skipped_missing_gemini_key", "pdf_attachment", None))
                }
                Kind::Pdf => pdf_inspection(bytes, ocr),
                Kind::Binary => Ok(result("metadata_only", "binary_attachment", None)),
            }
        }
    }

    enum Kind {
        Text,
        Pdf,
        Binary,
    }
    fn kind(filename: &str, mime_type: &str) -> Kind {
        let filename = filename.to_ascii_lowercase();
        let mime = mime_type.to_ascii_lowercase();
        if mime == "application/pdf" || filename.ends_with(".pdf") {
            Kind::Pdf
        } else if mime.starts_with("text/")
            || [".txt", ".md", ".csv", ".json", ".log"]
                .iter()
                .any(|ext| filename.ends_with(ext))
        {
            Kind::Text
        } else {
            Kind::Binary
        }
    }

    fn text_inspection(bytes: &[u8]) -> Inspection {
        let mut prefix = &bytes[..bytes.len().min(ANALYSIS_PREFIX_BYTES)];
        // Remove only an incomplete trailing code point, not invalid interior bytes.
        if let Err(error) = std::str::from_utf8(prefix)
            && error.error_len().is_none()
        {
            prefix = &prefix[..error.valid_up_to()];
        }
        let text = String::from_utf8_lossy(prefix);
        let normalized = text.split_whitespace().collect::<Vec<_>>().join(" ");
        let lowercase = normalized.to_lowercase();
        let category = if lowercase.contains("invoice") || lowercase.contains("billing") {
            "billing"
        } else if lowercase.contains("contract") {
            "contract"
        } else if lowercase.contains("incident") {
            "incident_report"
        } else if lowercase.contains("report") {
            "report"
        } else {
            "text_attachment"
        };
        result(
            "text_preview",
            category,
            Some(normalized.chars().take(2_000).collect()),
        )
    }

    fn pdf_inspection(bytes: &[u8], ocr: &dyn PdfOcrClient) -> Result<Inspection, InspectError> {
        let summary: String = ocr
            .recognize(bytes)
            .map_err(|_| InspectError::Ocr)?
            .chars()
            .take(4_000)
            .collect();
        if summary.trim().is_empty() {
            Ok(result("ocr_empty", "pdf_attachment", None))
        } else {
            Ok(result("ocr_complete", "pdf_attachment", Some(summary)))
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        use std::cell::Cell;

        struct MockOcr(Cell<usize>);
        impl PdfOcrClient for MockOcr {
            fn configured(&self) -> bool {
                true
            }
            fn recognize(&self, _: &[u8]) -> Result<String, String> {
                self.0.set(self.0.get() + 1);
                Ok("summary".into())
            }
        }

        #[test]
        fn preview_large_current_text_and_materialized_text() {
            let temp = tempfile::tempdir().unwrap();
            let root_path = temp.path().canonicalize().unwrap();
            let root = AttachmentRoot::open(&root_path).unwrap();
            let path = root_path.join("a.txt");
            let mut bytes = b"invoice ".to_vec();
            bytes.resize(256_001, b'x');
            std::fs::write(&path, &bytes).unwrap();
            let item = root
                .inspect(Some(&path), "a.txt", "text/plain", &DisabledPdfOcrClient)
                .unwrap();
            assert_eq!(
                (item.status, item.content_category),
                ("text_preview", "billing")
            );
            assert!(item.summary.unwrap().chars().count() <= 2_000);
            let item = root
                .materialize_and_inspect(
                    &path,
                    "a.txt",
                    "text/plain",
                    b"contract renewed",
                    &DisabledPdfOcrClient,
                )
                .unwrap();
            assert_eq!(item.content_category, "contract");
            assert_eq!(
                root.inspect(Some(&path), "a.txt", "text/plain", &DisabledPdfOcrClient)
                    .unwrap()
                    .content_category,
                "contract"
            );
        }

        #[test]
        fn pdf_is_probed_before_configuration_and_bounded() {
            let temp = tempfile::tempdir().unwrap();
            let root_path = temp.path().canonicalize().unwrap();
            let root = AttachmentRoot::open(&root_path).unwrap();
            let path = root_path.join("a.pdf");
            std::fs::write(&path, b"pdf").unwrap();
            assert_eq!(
                root.inspect(
                    Some(&path),
                    "a.pdf",
                    "application/pdf",
                    &DisabledPdfOcrClient
                )
                .unwrap()
                .status,
                "skipped_missing_gemini_key"
            );
            let mock = MockOcr(Cell::new(0));
            assert_eq!(
                root.inspect(Some(&path), "a.pdf", "application/pdf", &mock)
                    .unwrap()
                    .status,
                "ocr_complete"
            );
            assert_eq!(mock.0.get(), 1);
            std::fs::write(&path, vec![0; 15_000_001]).unwrap();
            assert_eq!(
                root.inspect(Some(&path), "a.pdf", "application/pdf", &mock)
                    .unwrap()
                    .status,
                "skipped_too_large"
            );
            assert_eq!(mock.0.get(), 1);
            let binary = root
                .materialize_and_inspect(
                    &root_path.join("large.bin"),
                    "large.bin",
                    "application/octet-stream",
                    &vec![0; 15_000_001],
                    &mock,
                )
                .unwrap();
            assert_eq!(
                (binary.status, binary.content_category),
                ("metadata_only", "binary_attachment")
            );
            assert_eq!(mock.0.get(), 1);
        }

        #[cfg(unix)]
        #[test]
        fn rejects_outside_and_symlink_before_ocr() {
            let temp = tempfile::tempdir().unwrap();
            let root_path = temp.path().canonicalize().unwrap();
            let root = AttachmentRoot::open(&root_path).unwrap();
            let outside = tempfile::NamedTempFile::new().unwrap();
            let link = root_path.join("link.pdf");
            std::os::unix::fs::symlink(outside.path(), &link).unwrap();
            let mock = MockOcr(Cell::new(0));
            assert!(
                root.inspect(Some(outside.path()), "a.pdf", "application/pdf", &mock)
                    .is_err()
            );
            assert!(
                root.inspect(Some(&link), "a.pdf", "application/pdf", &mock)
                    .is_err()
            );
            assert_eq!(mock.0.get(), 0);
        }
    }
}
