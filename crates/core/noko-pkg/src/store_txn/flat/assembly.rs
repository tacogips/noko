//! Durable cleanup of the exact owner-private source assembly for a batch.

use super::{Record, StoreGuard, TransactionError, missing};
use crate::{
    pkgtxn::{AssemblyAuthority, AssemblyInput},
    txn_target_digest::observe_target,
};
use noko_fsafe::{FileKind, Root, StatInfo, SyncMode};

struct Names {
    original: String,
    retired: String,
}

impl Names {
    fn new(kind: &str, id: &str) -> Self {
        Self {
            original: format!(".noko-{kind}-stage-{id}"),
            retired: format!(".noko-{kind}-assembly-retired-{id}"),
        }
    }
}

fn entries<'a>(
    id: &str,
    authority: Option<&'a AssemblyAuthority>,
) -> [(Names, Option<&'a AssemblyInput>); 2] {
    [
        (Names::new("pkg", id), authority.map(|value| &value.package)),
        (
            Names::new("skill", id),
            authority.and_then(|value| value.skills.as_ref()),
        ),
    ]
}

fn optional(parent: &Root, leaf: &str) -> Result<Option<StatInfo>, TransactionError> {
    let names = parent.names_at("")?;
    if names
        .iter()
        .any(|name| name != leaf && name.eq_ignore_ascii_case(leaf))
    {
        return Err(TransactionError::Unsafe);
    }
    let spelled = names.iter().any(|name| name == leaf);
    match parent.stat_at(leaf) {
        Ok(stat) if spelled => Ok(Some(stat)),
        Err(error) if missing(&error) && !spelled => Ok(None),
        Err(error) => Err(error.into()),
        Ok(_) => Err(TransactionError::Unsafe),
    }
}

fn require_owned(
    parent: &Root,
    leaf: &str,
    stat: StatInfo,
    expected: &AssemblyInput,
) -> Result<Root, TransactionError> {
    let info = stat.info;
    if info.kind != FileKind::Directory
        || info.uid != noko_fsafe::current_euid()
        || info.mode & 0o7777 != 0o700
        || info.identity.dev != expected.device
        || info.identity.ino != expected.inode
        || info.identity.dev != parent.identity().dev
    {
        return Err(TransactionError::Unsafe);
    }
    let opened = parent.open_dir(leaf)?;
    if opened.identity() != info.identity || optional(parent, leaf)? != Some(stat) {
        return Err(TransactionError::Unsafe);
    }
    Ok(opened)
}

fn verify_original(
    parent: &Root,
    leaf: &str,
    stat: StatInfo,
    input: &AssemblyInput,
) -> Result<Root, TransactionError> {
    let opened = require_owned(parent, leaf, stat, input)?;
    if observe_target(parent, leaf)?.as_deref() != Some(input.digest.as_str())
        || optional(parent, leaf)? != Some(stat)
    {
        return Err(TransactionError::Unsafe);
    }
    Ok(opened)
}

pub(super) fn require_ready(
    guard: &StoreGuard,
    id: &str,
    authority: &AssemblyAuthority,
) -> Result<(), TransactionError> {
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    let parent = guard.root();
    for (names, input) in entries(id, Some(authority)) {
        if optional(parent, &names.retired)?.is_some() {
            return Err(TransactionError::Unsafe);
        }
        match (optional(parent, &names.original)?, input) {
            (None, None) => {}
            (Some(stat), Some(input)) => {
                verify_original(parent, &names.original, stat, input)?;
            }
            _ => return Err(TransactionError::Unsafe),
        }
    }
    guard.require_current_lock()?;
    Ok(())
}

/// Borrow the copied recipe only from the exact prior verified source directory.
pub(crate) fn open_package_recipe(
    guard: &StoreGuard,
    record: &Record,
) -> Result<Option<Root>, TransactionError> {
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    let Some(assembly) = record
        .assembly
        .as_ref()
        .filter(|authority| !authority.retiring)
    else {
        return Ok(None);
    };
    let names = Names::new("pkg", &record.transaction_id);
    let parent = guard.root();
    if optional(parent, &names.retired)?.is_some() {
        return Err(TransactionError::Unsafe);
    }
    let stat = optional(parent, &names.original)?.ok_or(TransactionError::Unsafe)?;
    let recipe = verify_original(parent, &names.original, stat, &assembly.package)?;
    guard.require_current_lock()?;
    Ok(Some(recipe))
}

enum Placement {
    Original(StatInfo),
    Retired(StatInfo),
    Absent,
}

fn placement(
    root: &Root,
    names: &Names,
    input: Option<&AssemblyInput>,
) -> Result<Placement, TransactionError> {
    match (
        optional(root, &names.original)?,
        optional(root, &names.retired)?,
        input,
    ) {
        (None, None, _) => Ok(Placement::Absent),
        (Some(stat), None, Some(input)) => {
            verify_original(root, &names.original, stat, input)?;
            Ok(Placement::Original(stat))
        }
        (None, Some(stat), Some(input)) => {
            require_owned(root, &names.retired, stat, input)?;
            Ok(Placement::Retired(stat))
        }
        _ => Err(TransactionError::Unsafe),
    }
}

/// Call only after the durably marked transaction has independently proved
/// every live target settled and all its flat retirement artifacts absent.
pub(super) fn finish(guard: &StoreGuard, record: &Record) -> Result<(), TransactionError> {
    if !record.assembly_retiring() {
        return Err(TransactionError::Unsafe);
    }
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    let parent = guard.root();
    let [(package, package_input), (skills, skill_input)] =
        entries(&record.transaction_id, record.assembly.as_ref());
    let package_state = placement(parent, &package, package_input)?;
    let skill_state = placement(parent, &skills, skill_input)?;
    // The package recipe can be parked only after the skill scratch is gone.
    if !matches!(package_state, Placement::Original(_)) && !matches!(skill_state, Placement::Absent)
    {
        return Err(TransactionError::Unsafe);
    }
    let plans = [
        (skills, skill_input, skill_state),
        (package, package_input, package_state),
    ];
    for (names, input, state) in plans {
        guard.require_current_lock()?;
        let Some(input) = input else {
            continue;
        };
        let stat = match state {
            Placement::Absent => continue,
            Placement::Retired(stat) => stat,
            Placement::Original(stat) => {
                verify_original(parent, &names.original, stat, input)?;
                if optional(parent, &names.retired)?.is_some() {
                    return Err(TransactionError::Unsafe);
                }
                guard.require_current_lock()?;
                parent.rename_exclusive(&names.original, &names.retired)?;
                let moved = optional(parent, &names.retired)?.ok_or(TransactionError::Unsafe)?;
                if moved.info.identity != stat.info.identity
                    || optional(parent, &names.original)?.is_some()
                {
                    return Err(TransactionError::Unsafe);
                }
                verify_original(parent, &names.retired, moved, input)?;
                parent.sync_dir(SyncMode::FullBarrier)?;
                moved
            }
        };
        if optional(parent, &names.original)?.is_some() {
            return Err(TransactionError::Unsafe);
        }
        require_owned(parent, &names.retired, stat, input)?;
        parent.sync_dir(SyncMode::FullBarrier)?;
        guard.require_current_lock()?;
        if optional(parent, &names.retired)? != Some(stat) {
            return Err(TransactionError::Unsafe);
        }
        parent.remove_sealed_tree(&names.retired)?;
        parent.sync_dir(SyncMode::FullBarrier)?;
    }
    require_absent(guard, record)
}

pub(super) fn require_absent(guard: &StoreGuard, record: &Record) -> Result<(), TransactionError> {
    guard.require_current_lock()?;
    for (names, _) in entries(&record.transaction_id, None) {
        if optional(guard.root(), &names.original)?.is_some()
            || optional(guard.root(), &names.retired)?.is_some()
        {
            return Err(TransactionError::Unsafe);
        }
    }
    guard.root().sync_dir(SyncMode::FullBarrier)?;
    Ok(())
}
