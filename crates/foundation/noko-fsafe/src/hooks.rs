use crate::FsafeError;
/// Fault injection boundaries.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FaultPoint {
    BeforeLeafOpen,
    AfterTempWrite,
    BeforeRename,
    AfterRename,
    BeforeDirSync,
    ChildDirectory,
    LeafFile,
    BeforeVerification,
}
/// Injectable failures for exercising cleanup paths.
pub trait FaultHooks: Send + Sync {
    fn at(&self, point: FaultPoint, rel_path: &str) -> Result<(), FsafeError>;
}
/// Hooks that never inject faults.
#[derive(Debug, Default)]
pub struct NoopHooks;
impl FaultHooks for NoopHooks {
    fn at(&self, _: FaultPoint, _: &str) -> Result<(), FsafeError> {
        Ok(())
    }
}
