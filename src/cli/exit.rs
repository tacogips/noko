//! Stable process exit statuses.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ExitStatus(u8);

#[allow(non_upper_case_globals)]
impl ExitStatus {
    pub const Success: Self = Self(0);
    pub const Failure: Self = Self(1);
    pub const Usage: Self = Self(2);
    pub const LoopGate: Self = Self(3);
    pub const NoEvidence: Self = Self(4);
    pub const HandoverSuspended: Self = Self(5);
    pub const ContainerGuard: Self = Self(125);

    /// Return the numeric process exit code.
    pub fn code(&self) -> i32 {
        i32::from(self.0)
    }

    /// Preserve an ordinary child process exit code, failing closed for invalid values.
    pub fn child(code: i32) -> Self {
        u8::try_from(code).map_or(Self::Failure, Self)
    }
}
impl From<ExitStatus> for std::process::ExitCode {
    fn from(value: ExitStatus) -> Self {
        Self::from(value.0)
    }
}
