//! Shared PDF command dispatch.
#![forbid(unsafe_code)]

use noko_plugin_pdf_core::{Limits, PdfError, load::LoadedDocument};
use serde_json::Value;
use std::path::PathBuf;

mod args;
mod dispatch;
mod envelope;
#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;
mod help;
mod io;
mod process_entry;
pub use process_entry::run_process;
mod supervisor;
mod worker;
pub mod workflow;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SupervisorMode {
    InProcess,
    ChildProcess,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Role {
    Reader,
    Full,
}
#[derive(Debug, Clone)]
pub struct Context {
    pub working_directory: PathBuf,
    pub plugin_mode: bool,
    pub stdin: Vec<u8>,
    pub worker_executable: Option<PathBuf>,
    pub supervisor: SupervisorMode,
}
#[derive(Debug)]
pub struct Response {
    /// True when redaction failed and no response can safely be published.
    pub suppressed: bool,
    pub output: String,
    pub exit_code: u8,
}
pub struct WriteOutcome {
    pub files: Vec<(String, Vec<u8>)>,
    pub report: Value,
}
/// Filesystem-free write operations supplied only by the full tier.
pub trait WriteOps: Send + Sync {
    fn owned(&self) -> std::sync::Arc<dyn WriteOps>;
    fn merge(
        &self,
        documents: Vec<LoadedDocument>,
        params: &Value,
        limits: &Limits,
    ) -> Result<WriteOutcome, PdfError>;
    fn split(
        &self,
        documents: Vec<LoadedDocument>,
        params: &Value,
        limits: &Limits,
    ) -> Result<WriteOutcome, PdfError>;
    fn extract_pages(
        &self,
        documents: Vec<LoadedDocument>,
        params: &Value,
        limits: &Limits,
    ) -> Result<WriteOutcome, PdfError>;
    fn delete_pages(
        &self,
        documents: Vec<LoadedDocument>,
        params: &Value,
        limits: &Limits,
    ) -> Result<WriteOutcome, PdfError>;
    fn reorder(
        &self,
        documents: Vec<LoadedDocument>,
        params: &Value,
        limits: &Limits,
    ) -> Result<WriteOutcome, PdfError>;
    fn rotate(
        &self,
        documents: Vec<LoadedDocument>,
        params: &Value,
        limits: &Limits,
    ) -> Result<WriteOutcome, PdfError>;
    fn set_metadata(
        &self,
        documents: Vec<LoadedDocument>,
        params: &Value,
        limits: &Limits,
    ) -> Result<WriteOutcome, PdfError>;
    fn clear_metadata(
        &self,
        documents: Vec<LoadedDocument>,
        params: &Value,
        limits: &Limits,
    ) -> Result<WriteOutcome, PdfError>;
    fn optimize(
        &self,
        documents: Vec<LoadedDocument>,
        params: &Value,
        limits: &Limits,
    ) -> Result<WriteOutcome, PdfError>;
    fn encrypt(
        &self,
        documents: Vec<LoadedDocument>,
        params: &Value,
        limits: &Limits,
    ) -> Result<WriteOutcome, PdfError>;
    fn decrypt(
        &self,
        documents: Vec<LoadedDocument>,
        params: &Value,
        limits: &Limits,
    ) -> Result<WriteOutcome, PdfError>;
    fn execute(
        &self,
        operation: &str,
        documents: Vec<LoadedDocument>,
        params: &Value,
        limits: &Limits,
    ) -> Result<WriteOutcome, PdfError> {
        match operation {
            "merge" => self.merge(documents, params, limits),
            "split" => self.split(documents, params, limits),
            "extract-pages" => self.extract_pages(documents, params, limits),
            "delete-pages" => self.delete_pages(documents, params, limits),
            "reorder" => self.reorder(documents, params, limits),
            "rotate" => self.rotate(documents, params, limits),
            "set-metadata" => self.set_metadata(documents, params, limits),
            "clear-metadata" => self.clear_metadata(documents, params, limits),
            "optimize" => self.optimize(documents, params, limits),
            "encrypt" => self.encrypt(documents, params, limits),
            "decrypt" => self.decrypt(documents, params, limits),
            _ => Err(PdfError::new(
                noko_plugin_pdf_core::ErrorKind::Usage,
                "unknown write operation",
            )),
        }
    }
}

pub fn dispatch(
    role: Role,
    args: &[String],
    ctx: &Context,
    write_ops: Option<&dyn WriteOps>,
) -> Response {
    dispatch::dispatch(role, args, ctx, write_ops)
}
pub fn run_worker(stdin: &[u8], write_ops: Option<&dyn WriteOps>) -> (Vec<u8>, u8) {
    worker::run_worker(stdin, write_ops)
}

const REQUEST_OVERHEAD: u64 = 1024 * 1024;
/// Absolute bound on serialized worker requests.
// The default permits 64 inputs of 128 MiB, each independently base64 encoded.
pub const MAX_REQUEST_BYTES: u64 = (128_u64 * 1024 * 1024).div_ceil(3) * 4 * 64 + REQUEST_OVERHEAD;

/// Absolute bound on workflow envelopes, which contain paths rather than PDF data.
pub const MAX_WORKFLOW_REQUEST_BYTES: u64 =
    noko_plugin_pdf_core::limits::MAX_INPUT_BYTES_CAP + REQUEST_OVERHEAD;

/// Bound a worker request using its configured input limits.
pub fn worker_request_cap(limits: &noko_plugin_pdf_core::Limits) -> u64 {
    limits
        .max_input_bytes
        .div_ceil(3)
        .saturating_mul(4)
        .saturating_mul(limits.max_merge_inputs)
        .saturating_add(REQUEST_OVERHEAD)
        .min(MAX_REQUEST_BYTES)
}

fn check_worker_request_size(size: u64, limits: &Limits) -> Result<(), PdfError> {
    if size > worker_request_cap(limits) {
        return Err(PdfError::new(
            noko_plugin_pdf_core::ErrorKind::LimitExceeded,
            "worker request exceeds limit",
        ));
    }
    Ok(())
}

/// Bound a workflow envelope after reading its requested limits.
pub fn workflow_request_cap(max_input_bytes: u64) -> u64 {
    max_input_bytes
        .saturating_add(REQUEST_OVERHEAD)
        .min(MAX_WORKFLOW_REQUEST_BYTES)
}

#[cfg(test)]
mod request_cap_tests {
    use super::*;

    #[test]
    fn request_caps_follow_limits_and_have_absolute_ceiling() {
        let limits = noko_plugin_pdf_core::Limits {
            max_input_bytes: 3,
            max_merge_inputs: 2,
            ..Default::default()
        };
        assert_eq!(worker_request_cap(&limits), REQUEST_OVERHEAD + 8);
        assert_eq!(workflow_request_cap(3), REQUEST_OVERHEAD + 3);
        assert_eq!(worker_request_cap(&Default::default()), MAX_REQUEST_BYTES);
        assert_eq!(workflow_request_cap(u64::MAX), MAX_WORKFLOW_REQUEST_BYTES);
        assert!(workflow_request_cap(u64::MAX) < worker_request_cap(&Default::default()) / 8);
        let worst_case = 11_454_294_784;
        assert_eq!(worker_request_cap(&Default::default()), worst_case);
        assert!(check_worker_request_size(worst_case, &Default::default()).is_ok());
        assert!(check_worker_request_size(worst_case + 1, &Default::default()).is_err());
    }
}
