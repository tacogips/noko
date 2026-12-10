use crate::error::{ErrorKind, PdfError};
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tier {
    Reader,
    Full,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Operation {
    Info,
    Outline,
    Text,
    Pages,
    Attachments,
    Images,
    ExtractAttachments,
    ExtractImages,
    Validate,
    Merge,
    Split,
    ExtractPages,
    DeletePages,
    Reorder,
    Rotate,
    SetMetadata,
    Optimize,
    Decrypt,
    Encrypt,
    WorkflowRead,
    WorkflowWrite,
}
pub const fn operation_is_write(op: Operation) -> bool {
    matches!(
        op,
        Operation::Merge
            | Operation::Split
            | Operation::ExtractPages
            | Operation::DeletePages
            | Operation::Reorder
            | Operation::Rotate
            | Operation::SetMetadata
            | Operation::Optimize
            | Operation::Decrypt
            | Operation::Encrypt
            | Operation::WorkflowWrite
    )
}
pub fn admit(tier: Tier, op: Operation, _plugin_mode: bool) -> Result<(), PdfError> {
    if tier == Tier::Reader && operation_is_write(op) {
        Err(PdfError::new(
            ErrorKind::TierDenied,
            "operation requires full tier",
        ))
    } else {
        Ok(())
    }
}
#[derive(Debug, Clone, Copy, Default)]
pub struct OutputRequest {
    pub in_place: bool,
    pub in_place_flag: bool,
    pub target_exists: bool,
    pub force: bool,
    pub same_as_input: bool,
    pub plugin_mode: bool,
}
pub fn decide_output(r: &OutputRequest) -> Result<(), PdfError> {
    if (r.in_place && (!r.in_place_flag || r.plugin_mode)) || (r.same_as_input && !r.in_place) {
        return Err(PdfError::new(
            ErrorKind::PolicyDenied,
            "output policy denied",
        ));
    }
    if r.target_exists && !r.force {
        return Err(PdfError::new(ErrorKind::OutputExists, "output exists"));
    }
    Ok(())
}
