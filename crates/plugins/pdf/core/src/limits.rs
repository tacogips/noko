use crate::error::{ErrorKind, PdfError};
use serde::{Deserialize, Serialize};

pub const MAX_INPUT_BYTES_CAP: u64 = 1 << 30;
pub const MAX_OBJECTS_CAP: u64 = 5_000_000;
pub const MAX_PAGES_CAP: u64 = 100_000;
pub const MAX_STREAM_BYTES_CAP: u64 = 1 << 30;
pub const MAX_TOTAL_DECOMPRESSED_BYTES_CAP: u64 = 4 << 30;
pub const MAX_OUTPUT_BYTES_CAP: u64 = 4 << 30;
pub const MAX_TEXT_BYTES_CAP: u64 = 16 << 20;
pub const MAX_EXTRACTED_FILES_CAP: u64 = 1_000;
pub const MAX_MERGE_INPUTS_CAP: u64 = 64;
pub const TIMEOUT_MS_CAP: u64 = 600_000;
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", default, deny_unknown_fields)]
pub struct Limits {
    pub max_input_bytes: u64,
    pub max_objects: u64,
    pub max_pages: u64,
    pub max_stream_bytes: u64,
    pub max_total_decompressed_bytes: u64,
    pub max_output_bytes: u64,
    pub max_text_bytes: u64,
    pub max_extracted_files: u64,
    pub max_merge_inputs: u64,
    pub timeout_ms: u64,
}
impl Default for Limits {
    fn default() -> Self {
        Self {
            max_input_bytes: 128 << 20,
            max_objects: 500_000,
            max_pages: 10_000,
            max_stream_bytes: 64 << 20,
            max_total_decompressed_bytes: 512 << 20,
            max_output_bytes: 512 << 20,
            max_text_bytes: MAX_TEXT_BYTES_CAP,
            max_extracted_files: MAX_EXTRACTED_FILES_CAP,
            max_merge_inputs: MAX_MERGE_INPUTS_CAP,
            timeout_ms: 30_000,
        }
    }
}
impl Limits {
    pub fn validate(self) -> Result<Self, PdfError> {
        let pairs = [
            (self.max_input_bytes, MAX_INPUT_BYTES_CAP),
            (self.max_objects, MAX_OBJECTS_CAP),
            (self.max_pages, MAX_PAGES_CAP),
            (self.max_stream_bytes, MAX_STREAM_BYTES_CAP),
            (
                self.max_total_decompressed_bytes,
                MAX_TOTAL_DECOMPRESSED_BYTES_CAP,
            ),
            (self.max_output_bytes, MAX_OUTPUT_BYTES_CAP),
            (self.max_text_bytes, MAX_TEXT_BYTES_CAP),
            (self.max_extracted_files, MAX_EXTRACTED_FILES_CAP),
            (self.max_merge_inputs, MAX_MERGE_INPUTS_CAP),
            (self.timeout_ms, TIMEOUT_MS_CAP),
        ];
        if pairs.iter().any(|&(v, cap)| v == 0 || v > cap) {
            return Err(PdfError::new(ErrorKind::Usage, "invalid limit"));
        }
        Ok(self)
    }
}
