//! The one exception to "writable content is never executable".
//!
//! A plugin build hook ships inside its own private writable staging directory.
//! Only that identity-pinned file may execute there, and the profile keeps its
//! bytes and its path fixed for the whole confined run.

use std::path::Path;

use noko_fsafe::{FileKind, Identity};

use super::{denied, path_info, rule};
use crate::{SandboxError, ValidatedPolicy};

/// A build executable the host verified and pinned before preparation.
#[derive(Debug, Clone, Copy)]
pub(crate) struct PinnedBuildHook<'a> {
    pub(crate) path: &'a Path,
    pub(crate) identity: Identity,
}

/// Decide whether `program` needs, and qualifies for, the staging exception.
///
/// `Ok(false)` means the ordinary program rules apply. A pinned executable
/// inside the working directory that does not qualify is an error.
pub(super) fn admit(
    program: &Path,
    policy: &ValidatedPolicy,
    hook: PinnedBuildHook<'_>,
) -> Result<bool, SandboxError> {
    let working = policy.working_dir();
    if program.as_os_str() != hook.path.as_os_str() || !program.starts_with(working) {
        return Ok(false);
    }
    // Profile literals only protect the physical spelling of a path.
    if !std::fs::canonicalize(program)
        .is_ok_and(|physical| physical.as_os_str() == program.as_os_str())
    {
        return Err(denied("pinned build executable path is not canonical"));
    }
    let private = [policy.state_dir(), policy.home_dir(), policy.temp_dir()];
    let other_writes = policy
        .write_paths()
        .iter()
        .map(std::path::PathBuf::as_path)
        .filter(|write| *write != working);
    if private
        .into_iter()
        .chain(other_writes)
        .any(|write| program.starts_with(write))
    {
        return Err(denied("child executable is inside a writable sandbox path"));
    }
    let info = path_info(program)?;
    if info.identity != hook.identity || info.kind != FileKind::Regular {
        return Err(denied("pinned build executable changed"));
    }
    // A second name inside staging would let the hook rewrite its own content.
    if info.nlink != 1 {
        return Err(denied("pinned build executable has additional hard links"));
    }
    Ok(true)
}

/// Append the exception. It must follow every writable-path rule, because the
/// last matching rule wins.
pub(super) fn rules(
    profile: &mut String,
    executable: &Path,
    working_dir: &Path,
) -> Result<(), SandboxError> {
    rule(profile, "deny file-write*", "literal", executable)?;
    // Renaming or replacing any directory on the way to the executable would
    // move it out from under the literal rules. Modes stay fixed as well, so
    // the hook cannot loosen its private staging directory.
    for directory in executable
        .ancestors()
        .skip(1)
        .take_while(|directory| directory.starts_with(working_dir))
    {
        rule(profile, "deny file-write-unlink", "literal", directory)?;
        rule(profile, "deny file-write-mode", "literal", directory)?;
    }
    rule(profile, "allow process-exec", "literal", executable)
}
