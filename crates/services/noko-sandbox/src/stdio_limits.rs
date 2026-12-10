//! Bounds of the standard I/O node protocol, shared by every execution route.

use noko_procrun::CommandSpec;

/// Largest invocation line written to a node.
pub const MAX_STDIO_INPUT: u64 = 8 * 1024 * 1024;
/// Largest stdout a node may produce.
pub const MAX_STDIO_STDOUT: u64 = 8 * 1024 * 1024;
/// Stderr retained for the failure message; the rest is dropped.
pub const MAX_STDIO_STDERR: u64 = 64 * 1024;
/// Total output after which the process is stopped.
pub const MAX_STDIO_TOTAL: u64 = 2 * MAX_STDIO_STDOUT;

/// Output ceilings of one execution, in bytes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StdioLimits {
    /// Retained stdout.
    pub stdout: u64,
    /// Retained stderr.
    pub stderr: u64,
    /// Observed output of both streams, after which execution is stopped.
    pub total: u64,
}

impl StdioLimits {
    /// The widest ceilings of a node execution.
    pub const NODE: Self = Self {
        // One byte over the limit shows that output was dropped.
        stdout: MAX_STDIO_STDOUT + 1,
        stderr: MAX_STDIO_STDERR,
        total: MAX_STDIO_TOTAL,
    };

    /// The limits requested by `command`, never wider than [`Self::NODE`].
    #[must_use]
    pub fn of(command: &CommandSpec) -> Self {
        let bounded = |requested: Option<u64>, most: u64| requested.unwrap_or(most).min(most);
        Self {
            stdout: bounded(command.stdout_limit, Self::NODE.stdout),
            stderr: bounded(command.stderr_limit, Self::NODE.stderr),
            total: bounded(command.output_limit, Self::NODE.total),
        }
    }

    /// Whether retained streams of these lengths are within the limits.
    #[must_use]
    pub fn admits(self, stdout: usize, stderr: usize) -> bool {
        let (stdout, stderr) = (stdout as u64, stderr as u64);
        stdout <= self.stdout
            && stderr <= self.stderr
            && stdout.saturating_add(stderr) <= self.total
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn absent_and_wider_requests_are_bounded_by_the_node_limits() {
        let mut command = CommandSpec::new("/bin/true");
        command.stdout_limit = None;
        command.stderr_limit = None;
        command.output_limit = None;
        assert_eq!(StdioLimits::of(&command), StdioLimits::NODE);
        command.stdout_limit = Some(u64::MAX);
        command.stderr_limit = Some(u64::MAX);
        command.output_limit = Some(u64::MAX);
        assert_eq!(StdioLimits::of(&command), StdioLimits::NODE);
    }

    #[test]
    fn narrower_requests_are_kept() {
        let mut command = CommandSpec::new("/bin/true");
        command.stdout_limit = Some(3);
        command.stderr_limit = Some(2);
        command.output_limit = Some(4);
        assert_eq!(
            StdioLimits::of(&command),
            StdioLimits {
                stdout: 3,
                stderr: 2,
                total: 4
            }
        );
    }

    #[test]
    fn admission_checks_each_stream_and_their_sum() {
        let limits = StdioLimits {
            stdout: 3,
            stderr: 2,
            total: 4,
        };
        assert!(limits.admits(3, 1));
        assert!(limits.admits(2, 2));
        assert!(!limits.admits(4, 0));
        assert!(!limits.admits(0, 3));
        assert!(!limits.admits(3, 2));
        assert!(!limits.admits(usize::MAX, usize::MAX));
    }
}
