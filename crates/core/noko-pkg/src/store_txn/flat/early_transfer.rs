//! Durable ownership of scratch built before the first transaction journal.

mod build;
pub(super) mod locks;

use super::{
    BoundTarget, TransactionError, TransactionRoots, assembly, bind_targets, checked_lock_artifact,
    checked_lock_artifacts, classify, hash, lock_artifact_names, missing, preparation, seen,
};
use crate::{
    checked_file::CheckedFile,
    lockfile::LockFile,
    pkgtxn::{self, ArtifactBinding, Phase, Record},
    pkgtxn_recover::{Recovery, RollbackAction},
    store_lock::StoreGuard,
    txn_skill_stage::TEMP_PREFIX,
};
use noko_fsafe::{Container, FileKind, Identity, Root, StatInfo, SyncMode};
use serde::{Deserialize, Serialize};
use std::{collections::HashSet, io::Read};
use uuid::Uuid;

const PREFIX: &str = ".noko-flat-checkpoint-";
const FILE: &str = "checkpoint.json";
const LOCK_LEAF: &str = "lock";
const MAX_BYTES: u64 = 128 * 1024 * 1024;

#[derive(Clone, Copy)]
pub(super) enum LockSlot {
    Stage,
    Backup,
}

impl LockSlot {
    fn index(self) -> usize {
        match self {
            Self::Stage => 0,
            Self::Backup => 1,
        }
    }
}

pub(super) fn lock_scratch_prefix(id: &str, slot: LockSlot) -> String {
    let role = match slot {
        LockSlot::Stage => "stage",
        LockSlot::Backup => "backup",
    };
    format!(".noko-flat-lock-build-{id}-{role}-")
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Scratch {
    name: String,
    identity: ArtifactBinding,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct LockScratch {
    container: Scratch,
    leaf: Option<ArtifactBinding>,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct State {
    directory: ArtifactBinding,
    record: Record,
    prospective_lock: String,
    targets: Vec<Option<Scratch>>,
    locks: [Option<LockScratch>; 2],
    retiring_assembly: bool,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Envelope {
    checksum: String,
    state: State,
}

pub(super) struct Checkpoint {
    root: Root,
    name: String,
    state: State,
    stat: StatInfo,
    bytes: Vec<u8>,
}

fn unsafe_entry() -> TransactionError {
    TransactionError::Unsafe
}

fn canonical_id(value: &str) -> Result<Uuid, TransactionError> {
    Uuid::parse_str(value)
        .ok()
        .filter(|id| id.hyphenated().to_string() == value)
        .ok_or_else(unsafe_entry)
}

fn name_for(id: Uuid) -> String {
    format!("{PREFIX}{}", id.simple())
}

fn simple_uuid_suffix(name: &str, prefix: &str) -> bool {
    name.strip_prefix(prefix).is_some_and(|suffix| {
        Uuid::parse_str(suffix).is_ok_and(|id| id.simple().to_string() == suffix)
    })
}

fn target_scratch_name(name: &str) -> bool {
    name.strip_prefix(TEMP_PREFIX)
        .is_some_and(|suffix| canonical_id(suffix).is_ok())
}

fn check_private(stat: StatInfo, kind: FileKind) -> Result<(), TransactionError> {
    let expected = if kind == FileKind::Directory {
        0o700
    } else {
        0o600
    };
    if stat.info.kind != kind
        || stat.info.uid != noko_fsafe::current_euid()
        || stat.info.mode & 0o7777 != expected
        || (kind == FileKind::Regular && stat.info.nlink != 1)
    {
        return Err(unsafe_entry());
    }
    Ok(())
}

fn encode(state: &State) -> Result<Vec<u8>, TransactionError> {
    let data = serde_json::to_vec(state).map_err(|_| unsafe_entry())?;
    let bytes = serde_json::to_vec(&Envelope {
        checksum: hash(&data),
        state: state.clone(),
    })
    .map_err(|_| unsafe_entry())?;
    if bytes.len() as u64 > MAX_BYTES {
        return Err(unsafe_entry());
    }
    Ok(bytes)
}

fn read_checked(root: &Root) -> Result<(StatInfo, Vec<u8>), TransactionError> {
    let stat = root.stat_at(FILE)?;
    check_private(stat, FileKind::Regular)?;
    if stat.info.size > MAX_BYTES || !root.names_at("")?.iter().any(|name| name == FILE) {
        return Err(unsafe_entry());
    }
    let mut file = CheckedFile::open(root, FILE, stat)?;
    let mut bytes = Vec::new();
    (&mut file.file)
        .take(MAX_BYTES + 1)
        .read_to_end(&mut bytes)?;
    file.verify(root, FILE)?;
    if bytes.len() as u64 != stat.info.size {
        return Err(unsafe_entry());
    }
    Ok((stat, bytes))
}

fn validate_shape(state: &State) -> Result<Uuid, TransactionError> {
    let record = &state.record;
    let id = canonical_id(&record.transaction_id)?;
    let flat = record.flat_authority.as_ref().ok_or_else(unsafe_entry)?;
    if record.phase != Phase::Preparing
        || record.target_retirement.is_some()
        || record.assembly_retiring()
        || flat.preparation.is_some()
        || state.targets.len() != record.targets.len()
        || hash(state.prospective_lock.as_bytes()) != record.after_lock_digest
    {
        return Err(unsafe_entry());
    }
    let allowed = record.targets.iter().map(|t| t.live_path.clone()).collect();
    pkgtxn::validate(record, &allowed)?;
    LockFile::decode(state.prospective_lock.as_bytes()).map_err(|_| unsafe_entry())?;
    let mut scratch_names = HashSet::new();
    for (index, target) in state.targets.iter().enumerate() {
        if let Some(target) = target
            && (record.targets[index].after_digest.is_none()
                || target.identity.device != flat.target_parents[index].device
                || !target_scratch_name(&target.name)
                || !scratch_names.insert(target.name.as_str()))
        {
            return Err(unsafe_entry());
        }
    }
    for slot in [LockSlot::Stage, LockSlot::Backup] {
        if let Some(claim) = &state.locks[slot.index()]
            && (!simple_uuid_suffix(
                &claim.container.name,
                &lock_scratch_prefix(&record.transaction_id, slot),
            ) || claim.container.identity.device != flat.lock.device
                || claim
                    .leaf
                    .is_some_and(|leaf| leaf.device != flat.lock.device)
                || (matches!(slot, LockSlot::Backup) && record.before_lock_digest.is_none()))
        {
            return Err(unsafe_entry());
        }
    }
    Ok(id)
}

impl Checkpoint {
    pub(super) fn start(
        guard: &StoreGuard,
        record: &Record,
        new_lock: &[u8],
    ) -> Result<Self, TransactionError> {
        guard.require_exclusive()?;
        guard.require_current_lock()?;
        if Self::inspect(guard)?.is_some() {
            return Err(unsafe_entry());
        }
        let id = canonical_id(&record.transaction_id)?;
        let packages = guard.root();
        let container = Container::create(
            &packages.stable_path()?,
            &format!(".noko-flat-checkpoint-build-{id}-"),
        )?;
        let name = name_for(id);
        let state = State {
            directory: container.root().identity().into(),
            record: record.clone(),
            prospective_lock: std::str::from_utf8(new_lock)
                .map_err(|_| unsafe_entry())?
                .to_owned(),
            targets: vec![None; record.targets.len()],
            locks: [None, None],
            retiring_assembly: false,
        };
        let result = (|| {
            validate_shape(&state)?;
            let bytes = encode(&state)?;
            build::create(guard, id, &container)?;
            guard.require_current_lock()?;
            container.require_identity()?;
            container.root().write_atomic(FILE, &bytes, 0o600)?;
            container.root().sync_dir(SyncMode::FullBarrier)?;
            #[cfg(test)]
            if guard
                .root()
                .stat_at(".noko-test-checkpoint-build-stop")
                .is_ok()
            {
                std::process::exit(74);
            }
            let source = container
                .path()
                .file_name()
                .and_then(|name| name.to_str())
                .ok_or_else(unsafe_entry)?;
            guard.require_current_lock()?;
            container.require_identity()?;
            packages.rename_exclusive(source, &name)?;
            packages.sync_dir(SyncMode::FullBarrier)?;
            build::recover(guard)?;
            let root = packages.open_dir(&name)?;
            let (stat, captured) = read_checked(&root)?;
            if root.identity() != container.root().identity() || captured != bytes {
                return Err(unsafe_entry());
            }
            Ok(Self {
                root,
                name,
                state,
                stat,
                bytes,
            })
        })();
        if result.is_err() && container.require_identity().is_ok() {
            container.destroy()?;
        }
        result
    }

    fn inspect(guard: &StoreGuard) -> Result<Option<Self>, TransactionError> {
        guard.require_exclusive()?;
        guard.require_current_lock()?;
        build::recover(guard)?;
        let packages = guard.root();
        let mut result = None;
        for name in packages.names_at("")? {
            if !simple_uuid_suffix(&name, PREFIX) {
                continue;
            }
            let stat = packages.stat_at(&name)?;
            check_private(stat, FileKind::Directory)?;
            let root = packages.open_dir(&name)?;
            if root.stat_at("")? != stat {
                return Err(unsafe_entry());
            }
            if root.names_at("")?.is_empty() {
                continue;
            }
            if result.is_some() {
                return Err(unsafe_entry());
            }
            let (stat, bytes) = read_checked(&root)?;
            let envelope: Envelope = serde_json::from_slice(&bytes).map_err(|_| unsafe_entry())?;
            let state = envelope.state;
            let id = validate_shape(&state)?;
            if name != name_for(id)
                || state.directory != root.identity().into()
                || hash(&serde_json::to_vec(&state).map_err(|_| unsafe_entry())?)
                    != envelope.checksum
            {
                return Err(unsafe_entry());
            }
            result = Some(Self {
                root,
                name,
                state,
                stat,
                bytes,
            });
        }
        Ok(result)
    }

    fn require_current(&self, guard: &StoreGuard) -> Result<(), TransactionError> {
        guard.require_current_lock()?;
        let (stat, bytes) = read_checked(&self.root)?;
        if guard.root().open_dir(&self.name)?.identity() != self.root.identity()
            || stat != self.stat
            || bytes != self.bytes
        {
            return Err(unsafe_entry());
        }
        Ok(())
    }

    fn persist(&mut self, guard: &StoreGuard, state: State) -> Result<(), TransactionError> {
        self.require_current(guard)?;
        validate_shape(&state)?;
        let bytes = encode(&state)?;
        self.root.write_atomic(FILE, &bytes, 0o600)?;
        self.root.sync_dir(SyncMode::FullBarrier)?;
        let (stat, captured) = read_checked(&self.root)?;
        if captured != bytes {
            return Err(unsafe_entry());
        }
        self.state = state;
        self.bytes = bytes;
        self.stat = stat;
        self.require_current(guard)
    }

    pub(super) fn record_target(
        &mut self,
        guard: &StoreGuard,
        index: usize,
        name: &str,
        identity: Identity,
    ) -> Result<(), TransactionError> {
        let mut state = self.state.clone();
        let target = state.targets.get_mut(index).ok_or_else(unsafe_entry)?;
        if target.is_some() || state.retiring_assembly {
            return Err(unsafe_entry());
        }
        *target = Some(Scratch {
            name: name.to_owned(),
            identity: identity.into(),
        });
        self.persist(guard, state)
    }

    pub(super) fn record_lock_container(
        &mut self,
        guard: &StoreGuard,
        slot: LockSlot,
        name: &str,
        identity: Identity,
    ) -> Result<(), TransactionError> {
        let mut state = self.state.clone();
        let lock = &mut state.locks[slot.index()];
        if lock.is_some() || state.retiring_assembly {
            return Err(unsafe_entry());
        }
        *lock = Some(LockScratch {
            container: Scratch {
                name: name.to_owned(),
                identity: identity.into(),
            },
            leaf: None,
        });
        self.persist(guard, state)
    }

    pub(super) fn record_lock_leaf(
        &mut self,
        guard: &StoreGuard,
        slot: LockSlot,
        identity: Identity,
    ) -> Result<(), TransactionError> {
        let mut state = self.state.clone();
        let lock = state.locks[slot.index()]
            .as_mut()
            .ok_or_else(unsafe_entry)?;
        if lock.leaf.is_some() || state.retiring_assembly {
            return Err(unsafe_entry());
        }
        lock.leaf = Some(identity.into());
        self.persist(guard, state)
    }

    fn disarm(&self, guard: &StoreGuard) -> Result<(), TransactionError> {
        self.require_current(guard)?;
        let container = Container::open(&guard.root().stable_path()?.join(&self.name), PREFIX)?;
        if container.root().identity() != self.root.identity() {
            return Err(unsafe_entry());
        }
        container.destroy()?;
        guard.root().sync_dir(SyncMode::FullBarrier)?;
        Ok(())
    }
}

/// Read enough of the private early checkpoint to reconstruct target authority.
pub(crate) fn authorization_input(
    guard: &StoreGuard,
) -> Result<Option<(Record, Option<String>)>, TransactionError> {
    Ok(Checkpoint::inspect(guard)?.map(|checkpoint| {
        let state = checkpoint.state;
        (
            state.record,
            (!state.retiring_assembly).then_some(state.prospective_lock),
        )
    }))
}

fn optional_exact(parent: &Root, name: &str) -> Result<Option<StatInfo>, TransactionError> {
    let entries = parent.names_at("")?;
    if entries
        .iter()
        .any(|entry| entry != name && entry.eq_ignore_ascii_case(name))
    {
        return Err(unsafe_entry());
    }
    let spelled = entries.iter().any(|entry| entry == name);
    match parent.stat_at(name) {
        Ok(stat) if spelled => Ok(Some(stat)),
        Err(error) if missing(&error) && !spelled => Ok(None),
        Err(error) => Err(error.into()),
        _ => Err(unsafe_entry()),
    }
}

fn check_owned(
    stat: StatInfo,
    identity: ArtifactBinding,
    kind: FileKind,
) -> Result<(), TransactionError> {
    if stat.info.identity
        != (Identity {
            dev: identity.device,
            ino: identity.inode,
        })
        || stat.info.kind != kind
        || stat.info.uid != noko_fsafe::current_euid()
        || (kind == FileKind::Regular && stat.info.nlink != 1)
    {
        return Err(unsafe_entry());
    }
    Ok(())
}

fn verify_targets(state: &State, targets: &[BoundTarget]) -> Result<(), TransactionError> {
    preparation::require_unmoved_targets(targets)?;
    for (target, claim) in targets.iter().zip(&state.targets) {
        let layout = &target.layout;
        let staged = optional_exact(&layout.parent, &layout.stage)?;
        let Some(claim) = claim else {
            if staged.is_some() {
                return Err(unsafe_entry());
            }
            continue;
        };
        let scratch = optional_exact(&layout.parent, &claim.name)?;
        if (staged.is_some() && scratch.is_some())
            || (state.retiring_assembly && (staged.is_some() || scratch.is_some()))
        {
            return Err(unsafe_entry());
        }
        if let Some(stat) = scratch {
            check_owned(stat, claim.identity, layout.kind)?;
        }
        if let Some(stat) = staged {
            check_owned(stat, claim.identity, layout.kind)?;
            let measured =
                seen(&layout.parent, &layout.stage, layout.kind)?.ok_or_else(unsafe_entry)?;
            if target.record.after_digest.as_deref() != Some(measured.digest.as_str())
                || measured.stat != stat
            {
                return Err(unsafe_entry());
            }
        }
    }
    Ok(())
}

fn lock_name(record: &Record, slot: LockSlot) -> String {
    let (stage, backup) = lock_artifact_names(record);
    match slot {
        LockSlot::Stage => stage,
        LockSlot::Backup => backup,
    }
}

fn verify_locks(roots: &TransactionRoots<'_>, state: &State) -> Result<(), TransactionError> {
    for slot in [LockSlot::Stage, LockSlot::Backup] {
        let record = &state.record;
        let name = lock_name(record, slot);
        let digest = match slot {
            LockSlot::Stage => Some(record.after_lock_digest.as_str()),
            LockSlot::Backup => record.before_lock_digest.as_deref(),
        };
        let staged = checked_lock_artifact(roots, &name, digest)?.map(ArtifactBinding::from);
        let Some(claim) = &state.locks[slot.index()] else {
            if staged.is_some() {
                return Err(unsafe_entry());
            }
            continue;
        };
        if staged.is_some() && staged != claim.leaf || state.retiring_assembly && staged.is_some() {
            return Err(unsafe_entry());
        }
        if let Some(stat) = optional_exact(roots.lock, &claim.container.name)? {
            check_private(stat, FileKind::Directory)?;
            check_owned(stat, claim.container.identity, FileKind::Directory)?;
            let dir = roots.lock.open_dir(&claim.container.name)?;
            if dir.stat_at("")? != stat || state.retiring_assembly {
                return Err(unsafe_entry());
            }
            let leaves = dir.names_at("")?;
            if leaves.len() > 1 || (staged.is_some() && !leaves.is_empty()) {
                return Err(unsafe_entry());
            }
            for leaf in leaves {
                if leaf != LOCK_LEAF
                    && !leaf
                        .strip_prefix(".noko-")
                        .is_some_and(|id| canonical_id(id).is_ok())
                {
                    return Err(unsafe_entry());
                }
                let stat = dir.stat_at(&leaf)?;
                check_private(stat, FileKind::Regular)?;
                if leaf == LOCK_LEAF {
                    if staged.is_some() {
                        return Err(unsafe_entry());
                    }
                    if let Some(inode) = claim.leaf {
                        check_owned(stat, inode, FileKind::Regular)?;
                    }
                }
            }
        }
    }
    Ok(())
}

fn retire_targets(
    guard: &StoreGuard,
    state: &State,
    targets: &[BoundTarget],
) -> Result<(), TransactionError> {
    for (target, claim) in targets.iter().zip(&state.targets) {
        let Some(claim) = claim else {
            continue;
        };
        guard.require_current_lock()?;
        let layout = &target.layout;
        layout.require_current_parent()?;
        let parent = &layout.parent;
        if let Some(staged) = optional_exact(parent, &layout.stage)? {
            check_owned(staged, claim.identity, layout.kind)?;
            parent.rename_exclusive(&layout.stage, &claim.name)?;
            if let Err(error) =
                check_owned(parent.stat_at(&claim.name)?, claim.identity, layout.kind)
            {
                parent.rename_exclusive(&claim.name, &layout.stage)?;
                return Err(error);
            }
            parent.sync_dir(SyncMode::FullBarrier)?;
        }
        if let Some(scratch) = optional_exact(parent, &claim.name)? {
            check_owned(scratch, claim.identity, layout.kind)?;
            if layout.kind == FileKind::Directory {
                parent.remove_sealed_tree(&claim.name)?;
            } else {
                parent.unlink_at(&claim.name)?;
            }
            parent.sync_dir(SyncMode::FullBarrier)?;
        }
    }
    Ok(())
}

fn retire_locks(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    state: &State,
) -> Result<(), TransactionError> {
    for slot in [LockSlot::Stage, LockSlot::Backup] {
        let Some(claim) = &state.locks[slot.index()] else {
            continue;
        };
        guard.require_current_lock()?;
        let flat = state
            .record
            .flat_authority
            .as_ref()
            .ok_or_else(unsafe_entry)?;
        roots.require_flat_store(guard, flat)?;
        let name = lock_name(&state.record, slot);
        if let Some(stat) = optional_exact(roots.lock, &name)? {
            check_owned(
                stat,
                claim.leaf.ok_or_else(unsafe_entry)?,
                FileKind::Regular,
            )?;
            roots.lock.unlink_at(&name)?;
            roots.lock.sync_dir(SyncMode::FullBarrier)?;
        }
        if let Some(stat) = optional_exact(roots.lock, &claim.container.name)? {
            check_owned(stat, claim.container.identity, FileKind::Directory)?;
            let container = Container::open(
                &roots.lock.stable_path()?.join(&claim.container.name),
                &lock_scratch_prefix(&state.record.transaction_id, slot),
            )?;
            if container.root().identity() != stat.info.identity {
                return Err(unsafe_entry());
            }
            container.destroy()?;
            roots.lock.sync_dir(SyncMode::FullBarrier)?;
        }
    }
    Ok(())
}

impl Checkpoint {
    fn verify_handoff(
        &self,
        guard: &StoreGuard,
        roots: &TransactionRoots<'_>,
        record: &Record,
    ) -> Result<(), TransactionError> {
        self.require_current(guard)?;
        let mut prepared = record.clone();
        let authority = prepared
            .flat_authority
            .as_mut()
            .and_then(|flat| flat.preparation.take())
            .ok_or_else(unsafe_entry)?;
        if self.state.record.db_sync_intent.is_none() {
            prepared.db_sync_intent = None;
        }
        if self.state.retiring_assembly || prepared != self.state.record {
            return Err(unsafe_entry());
        }
        let stages: Vec<_> = self
            .state
            .targets
            .iter()
            .map(|scratch| scratch.as_ref().map(|scratch| scratch.identity))
            .collect();
        if authority.stages != stages
            || self.state.locks[0].as_ref().and_then(|lock| lock.leaf)
                != Some(authority.staged_lock)
            || self.state.locks[1].as_ref().and_then(|lock| lock.leaf) != authority.backup_lock
        {
            return Err(unsafe_entry());
        }
        let paths = record
            .targets
            .iter()
            .map(|target| target.live_path.clone())
            .collect();
        let targets = bind_targets(guard, roots, record, &paths)?;
        if let Some(assembly) = &record.assembly {
            assembly::require_ready(guard, &record.transaction_id, assembly)?;
        }
        require_unpublished_preimages(guard, roots, record, &paths, &targets)?;
        verify_targets(&self.state, &targets)?;
        verify_locks(roots, &self.state)?;
        checked_lock_artifacts(roots, record)?;
        for (target, claim) in targets.iter().zip(&self.state.targets) {
            if let Some(claim) = claim
                && (optional_exact(&target.layout.parent, &claim.name)?.is_some()
                    || optional_exact(&target.layout.parent, &target.layout.stage)?.is_none())
            {
                return Err(unsafe_entry());
            }
        }
        for claim in self.state.locks.iter().flatten() {
            if optional_exact(roots.lock, &claim.container.name)?.is_some() {
                return Err(unsafe_entry());
            }
        }
        Ok(())
    }

    pub(super) fn handoff(
        &self,
        guard: &StoreGuard,
        roots: &TransactionRoots<'_>,
        record: &Record,
    ) -> Result<(), TransactionError> {
        self.verify_handoff(guard, roots, record)?;
        self.disarm(guard)
    }
}

pub(super) fn verify_candidate(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &Record,
) -> Result<(), TransactionError> {
    if let Some(checkpoint) = Checkpoint::inspect(guard)? {
        checkpoint.verify_handoff(guard, roots, record)?;
    }
    Ok(())
}

pub(super) fn recover_handoff(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &Record,
    authorized: &HashSet<String>,
) -> Result<(), TransactionError> {
    if let Some(checkpoint) = Checkpoint::inspect(guard)? {
        if record
            .targets
            .iter()
            .any(|target| !authorized.contains(&target.live_path))
        {
            return Err(unsafe_entry());
        }
        checkpoint.handoff(guard, roots, record)?;
    }
    Ok(())
}

fn require_unpublished_preimages(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &Record,
    claimed: &HashSet<String>,
    targets: &[BoundTarget],
) -> Result<(), TransactionError> {
    let live_lock = roots.read_selected(record)?;
    if live_lock.as_deref().map(hash) != record.before_lock_digest
        || !matches!(
            classify(guard, roots, record, claimed, targets)?,
            Recovery::RollBack(actions) if actions.iter().all(|action| *action == RollbackAction::None)
        )
    {
        return Err(unsafe_entry());
    }
    Ok(())
}

pub(super) fn recover(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    authorized: &HashSet<String>,
) -> Result<(), TransactionError> {
    let Some(mut checkpoint) = Checkpoint::inspect(guard)? else {
        return Ok(());
    };
    let state = &checkpoint.state;
    let record = &state.record;
    let claimed = record
        .targets
        .iter()
        .map(|target| target.live_path.clone())
        .collect();
    if !state.retiring_assembly && !HashSet::is_subset(&claimed, authorized) {
        return Err(unsafe_entry());
    }
    let targets = bind_targets(guard, roots, record, &claimed)?;
    require_unpublished_preimages(guard, roots, record, &claimed, &targets)?;
    verify_targets(state, &targets)?;
    verify_locks(roots, state)?;
    if !state.retiring_assembly {
        if let Some(authority) = &record.assembly {
            assembly::require_ready(guard, &record.transaction_id, authority)?;
        }
        checkpoint.require_current(guard)?;
        retire_targets(guard, state, &targets)?;
        retire_locks(guard, roots, state)?;
        let mut next = state.clone();
        next.retiring_assembly = true;
        checkpoint.persist(guard, next)?;
    }
    let mut settled = checkpoint.state.record.clone();
    if let Some(authority) = &mut settled.assembly {
        authority.retiring = true;
        assembly::finish(guard, &settled)?;
    }
    checkpoint.disarm(guard)
}
