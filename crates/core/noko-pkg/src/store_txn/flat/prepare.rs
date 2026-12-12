//! Build the complete independently authorized flat target set before journaling.

use super::{
    TransactionError, TransactionRoots, check_guard, digest_of, early_transfer, execute_staged,
    hash, journal_bytes, missing, seen,
};
use crate::{
    index::package_filesystem_key,
    installed::capture_admission_receipt,
    integrity::inspect_pinned_package,
    lockfile::{LOCK_LIMIT, LockFile},
    package_store::StagedBatch,
    pkgtxn::{self, Phase, Record, Target, TargetKind},
    skills::{self, ProjectionKind},
    store_lock::StoreGuard,
    txn_skill_paths::logical_skill_path,
    txn_skill_stage::{transfer_receipt, transfer_registered},
    txn_target_digest::observe_target,
};
use noko_fsafe::{FileKind, Root, SyncMode};
use std::{
    collections::{HashMap, HashSet},
    path::{Component, Path, PathBuf},
};

#[derive(Debug)]
enum Source {
    Tree(String),
    Receipt(Vec<u8>),
    Skill(String, PathBuf),
}

struct Proposed {
    target: Target,
    source: Source,
    kind: FileKind,
}

pub(in crate::store_txn) fn publish_batch(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    batch: &StagedBatch,
    recovery_authorized: &HashSet<String>,
    new_lock: &[u8],
) -> Result<(), TransactionError> {
    publish_batch_with_hook(
        guard,
        roots,
        batch,
        recovery_authorized,
        new_lock,
        crate::DbSyncOperation::Update,
        None,
    )
}

pub(in crate::store_txn) fn publish_batch_with_hook(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    batch: &StagedBatch,
    recovery_authorized: &HashSet<String>,
    new_lock: &[u8],
    operation: crate::DbSyncOperation,
    hook: Option<&dyn crate::PackageDbSyncHook>,
) -> Result<(), TransactionError> {
    if new_lock.len() as u64 > LOCK_LIMIT {
        return Err(TransactionError::Unsafe);
    }
    super::recover_with_hook(guard, roots, recovery_authorized, hook)?;
    check_guard(guard, roots)?;
    if batch.packages.is_empty() {
        return Err(TransactionError::Unsafe);
    }
    let assembly = batch.assembly.as_ref().ok_or(TransactionError::Unsafe)?;
    if assembly.retiring {
        return Err(TransactionError::Unsafe);
    }
    super::assembly::require_ready(guard, &batch.transaction_id.to_string(), assembly)?;
    let proposed = proposals(guard, roots, batch, new_lock)?;
    let targets: Vec<_> = proposed
        .iter()
        .map(|target| target.target.clone())
        .collect();
    let allowed: HashSet<_> = targets
        .iter()
        .map(|target| target.live_path.clone())
        .collect();
    let id = batch.transaction_id.to_string();
    let before = roots.read_leaf(roots.name())?.as_deref().map(hash);
    let after = hash(new_lock);
    let mut record = Record {
        transaction_id: id.clone(),
        phase: Phase::Preparing,
        db_sync_intent: None,
        lock_changed: before.as_ref() != Some(&after),
        before_lock_digest: before,
        after_lock_digest: after,
        lock_authority: Some(roots.authority()?),
        flat_authority: None,
        assembly: None,
        target_retirement: None,
        targets,
    };
    roots.validate(&record)?;
    pkgtxn::validate(&record, &allowed)?;
    let started = (|| {
        for proposal in &proposed {
            match &proposal.source {
                Source::Receipt(_) => {
                    let receipt_root = make_parent(guard.root(), ".pkg-admissions", 0o700)?;
                    let info = receipt_root.stat_at("")?.info;
                    if info.uid != noko_fsafe::current_euid() || info.mode & 0o7777 != 0o700 {
                        return Err(TransactionError::Unsafe);
                    }
                }
                Source::Skill(_, destination) => {
                    let parent = destination.parent().ok_or(TransactionError::Unsafe)?;
                    create_skill_parent(parent)?;
                }
                Source::Tree(_) => {}
            }
        }
        let bound = super::prepare_authority(guard, roots, &mut record, &allowed)?;
        super::require_private_live_receipts(&bound)?;
        record.assembly = Some(assembly.clone());
        let mut checkpoint = early_transfer::Checkpoint::start(guard, &record, new_lock)?;
        let lock_file = LockFile::decode(new_lock).map_err(|_| TransactionError::Unsafe)?;
        let mut staged_packages = Vec::with_capacity(batch.packages.len());
        let mut writer_stages = Vec::with_capacity(proposed.len());
        for (index, (proposal, target)) in proposed.iter().zip(bound).enumerate() {
            let layout = target.layout;
            if layout.kind != proposal.kind
                || digest_of(&seen(&layout.parent, &layout.live, layout.kind)?)
                    != proposal.target.before_digest.as_deref()
                || seen(&layout.parent, &layout.stage, layout.kind)?.is_some()
                || seen(&layout.parent, &layout.backup, layout.kind)?.is_some()
                || seen(&layout.parent, &layout.discard, layout.kind)?.is_some()
            {
                return Err(TransactionError::Unsafe);
            }
            if let Source::Skill(_, destination) = &proposal.source
                && layout.parent_path.join(&layout.live).as_os_str() != destination.as_os_str()
            {
                return Err(TransactionError::Unsafe);
            }
            let digest = proposal
                .target
                .after_digest
                .as_ref()
                .ok_or(TransactionError::Unsafe)?;
            let register =
                |name: &str, identity| checkpoint.record_target(guard, index, name, identity);
            let identity = match &proposal.source {
                Source::Tree(relative) | Source::Skill(relative, _) => transfer_registered(
                    guard.root(),
                    relative,
                    layout.kind,
                    digest,
                    &layout,
                    register,
                )?,
                Source::Receipt(bytes) => transfer_receipt(bytes, digest, &layout, register)?,
            };
            if proposal.target.kind == TargetKind::Package
                && let Some(pkg) = batch
                    .packages
                    .iter()
                    .find(|pkg| format!("packages/{}", pkg.live_path) == proposal.target.live_path)
            {
                let version = lock_file
                    .packages
                    .get(&pkg.name)
                    .and_then(|entry| entry.version.clone());
                staged_packages.push(crate::PreparedSyncPackage {
                    name: pkg.name.clone(),
                    version,
                    staged_relative_path: layout.stage.clone(),
                    staged_root_path: layout.parent_path.join(&layout.stage),
                    before_digest: pkg.before_digest.clone(),
                    after_digest: pkg.after_digest.clone(),
                });
            }
            writer_stages.push(identity);
        }
        guard.require_current_lock()?;
        let hint = super::PrepareHint {
            operation,
            staged_packages,
            removed_packages: Vec::new(),
        };
        execute_staged(
            guard,
            roots,
            &mut record,
            &allowed,
            new_lock,
            (Some(&writer_stages), Some(&mut checkpoint)),
            hook,
            Some(&hint),
        )
    })();
    if started.is_err()
        && matches!(journal_bytes(guard), Ok(None))
        && matches!(
            crate::txn_journal_io::inspect_preparing_candidate(guard),
            Ok(None)
        )
    {
        early_transfer::recover(guard, roots, &allowed)?;
    }
    started
}

fn check_physical_live_paths<'a>(
    guard: &StoreGuard,
    package_targets: &[Proposed],
    skill_destinations: impl Iterator<Item = &'a PathBuf>,
) -> Result<(), TransactionError> {
    let packages = guard.root().stable_path()?;
    let mut physical = HashSet::new();
    for proposal in package_targets {
        let suffix = proposal
            .target
            .live_path
            .strip_prefix("packages/")
            .ok_or(TransactionError::Unsafe)?;
        if !physical.insert(packages.join(suffix)) {
            return Err(TransactionError::Unsafe);
        }
    }
    for skill in skill_destinations {
        if !physical.insert(skill.clone()) {
            return Err(TransactionError::Unsafe);
        }
    }
    super::require_disjoint_paths(&physical)
}

fn proposals(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    batch: &StagedBatch,
    new_lock: &[u8],
) -> Result<Vec<Proposed>, TransactionError> {
    let skill_scope = roots.skill_scope.ok_or(TransactionError::Unsafe)?;
    let lock = LockFile::decode(new_lock).map_err(|_| TransactionError::Unsafe)?;
    let id = batch.transaction_id.to_string();
    let mut result = Vec::new();
    let mut projected = HashMap::new();
    for package in &batch.packages {
        let key = package_filesystem_key(&package.name);
        if package.live_path != key || package.stage_path != format!(".noko-pkg-stage-{id}/{key}") {
            return Err(TransactionError::Unsafe);
        }
        let source = guard.root().open_dir(&package.stage_path)?;
        let entry = lock
            .packages
            .get(&package.name)
            .ok_or(TransactionError::Unsafe)?;
        let raw =
            observe_target(guard.root(), &package.stage_path)?.ok_or(TransactionError::Unsafe)?;
        let inspected = inspect_pinned_package(&source).map_err(|_| TransactionError::Unsafe)?;
        if inspected.digest() != package.after_digest
            || entry.trusted_digest().ok() != Some(inspected.digest())
        {
            return Err(TransactionError::Unsafe);
        }
        let receipt = capture_admission_receipt(guard, roots.lock, &source, entry)
            .map_err(|_| TransactionError::Unsafe)?;
        if receipt.bytes != package.receipt.bytes
            || receipt.store_relative_path != package.receipt.store_relative_path
            || observe_target(guard.root(), &package.stage_path)?.as_ref() != Some(&raw)
            || guard.root().open_dir(&package.stage_path)?.identity() != source.identity()
            || digest_of(&seen(guard.root(), &key, FileKind::Directory)?)
                != package.before_digest.as_deref()
        {
            return Err(TransactionError::Unsafe);
        }
        if let Some((_, workflow)) = &inspected.manifests().workflow {
            for projection in skills::plan_skill_projections(&source, workflow, skill_scope)
                .map_err(|_| TransactionError::Unsafe)?
            {
                let (logical, kind) = logical_skill_path(skill_scope, projection.destination())
                    .map_err(|_| TransactionError::Unsafe)?;
                if kind != projection.kind()
                    || projected
                        .insert(projection.destination().to_owned(), (logical, kind))
                        .is_some()
                {
                    return Err(TransactionError::Unsafe);
                }
            }
        }
        result.push(Proposed {
            target: proposal(
                TargetKind::Package,
                format!("packages/{key}"),
                &id,
                package.before_digest.clone(),
                raw,
            )?,
            source: Source::Tree(package.stage_path.clone()),
            kind: FileKind::Directory,
        });
        result.push(Proposed {
            target: proposal(
                TargetKind::Receipt,
                format!("packages/{}", receipt.store_relative_path),
                &id,
                observe_target(guard.root(), &receipt.store_relative_path)?,
                hash(&receipt.bytes),
            )?,
            source: Source::Receipt(receipt.bytes),
            kind: FileKind::Regular,
        });
    }
    check_physical_live_paths(guard, &result, projected.keys())?;
    for skill in &batch.skills {
        skill
            .before
            .require_unchanged()
            .map_err(|_| TransactionError::Unsafe)?;
        let (logical, kind) = projected
            .remove(&skill.destination)
            .ok_or(TransactionError::Unsafe)?;
        if skill.before.destination().as_os_str() != skill.destination.as_os_str()
            || !valid_skill_stage(&id, &skill.stage_path)
        {
            return Err(TransactionError::Unsafe);
        }
        let kind = match kind {
            ProjectionKind::Directory => FileKind::Directory,
            ProjectionKind::File => FileKind::Regular,
        };
        if digest_of(&seen(guard.root(), &skill.stage_path, kind)?) != Some(skill.digest.as_str()) {
            return Err(TransactionError::Unsafe);
        }
        let observed = if let Some(stat) = skill.before.entry() {
            let parent_path = skill.destination.parent().ok_or(TransactionError::Unsafe)?;
            let parent = Root::open(parent_path, true, None)?;
            if parent.stable_path()?.as_os_str() != parent_path.as_os_str() {
                return Err(TransactionError::Unsafe);
            }
            let leaf = skill
                .destination
                .file_name()
                .and_then(|leaf| leaf.to_str())
                .ok_or(TransactionError::Unsafe)?;
            let found = seen(&parent, leaf, kind)?.ok_or(TransactionError::Unsafe)?;
            if found.stat != stat {
                return Err(TransactionError::Unsafe);
            }
            Some(found.digest)
        } else {
            None
        };
        skill
            .before
            .require_unchanged()
            .map_err(|_| TransactionError::Unsafe)?;
        result.push(Proposed {
            target: proposal(
                TargetKind::Skill,
                logical,
                &id,
                observed,
                skill.digest.clone(),
            )?,
            source: Source::Skill(skill.stage_path.clone(), skill.destination.clone()),
            kind,
        });
    }
    Ok(result)
}

fn valid_skill_stage(id: &str, path: &str) -> bool {
    let mut parts = path.split('/');
    parts.next() == Some(format!(".noko-skill-stage-{id}").as_str())
        && parts
            .next()
            .and_then(|slot| slot.strip_prefix("slot-"))
            .is_some_and(|value| {
                value
                    .parse::<usize>()
                    .is_ok_and(|parsed| parsed.to_string() == value)
            })
        && parts.next() == Some("projection")
        && parts.next().is_none()
}

fn proposal(
    kind: TargetKind,
    live: String,
    id: &str,
    before: Option<String>,
    after: String,
) -> Result<Target, TransactionError> {
    let (parent, leaf) = live.rsplit_once('/').ok_or(TransactionError::Unsafe)?;
    let prefix = match kind {
        TargetKind::Package => "pkg",
        TargetKind::Receipt => "receipt",
        TargetKind::Skill => "skill",
    };
    Ok(Target {
        kind,
        backup_path: format!("{parent}/.noko-{prefix}-backup-{id}/{leaf}"),
        live_path: live,
        before_digest: before,
        after_digest: Some(after),
    })
}

fn make_parent(parent: &Root, name: &str, mode: u32) -> Result<Root, TransactionError> {
    let stat = match parent.stat_at(name) {
        Ok(stat) => stat,
        Err(error) if missing(&error) => {
            if parent
                .names_at("")?
                .iter()
                .any(|found| found.eq_ignore_ascii_case(name))
            {
                return Err(TransactionError::Unsafe);
            }
            parent.mkdir_at(name, mode)?;
            parent.sync_dir(SyncMode::FullBarrier)?;
            parent.stat_at(name)?
        }
        Err(error) => return Err(error.into()),
    };
    if stat.info.kind != FileKind::Directory
        || !parent.names_at("")?.iter().any(|found| found == name)
    {
        return Err(TransactionError::Unsafe);
    }
    let dir = parent.open_dir(name)?;
    if dir.identity() != stat.info.identity {
        return Err(TransactionError::Unsafe);
    }
    Ok(dir)
}

fn create_skill_parent(path: &Path) -> Result<(), TransactionError> {
    let relative = path
        .strip_prefix("/")
        .map_err(|_| TransactionError::Unsafe)?;
    let mut parent = Root::open(Path::new("/"), true, None)?;
    let mut prefix = PathBuf::from("/");
    for component in relative.components() {
        let Component::Normal(leaf) = component else {
            return Err(TransactionError::Unsafe);
        };
        if parent.stable_path()?.as_os_str() != prefix.as_os_str() {
            return Err(TransactionError::Unsafe);
        }
        let leaf = leaf.to_str().ok_or(TransactionError::Unsafe)?;
        parent = make_parent(&parent, leaf, 0o700)?;
        prefix.push(leaf);
    }
    if parent.stable_path()?.as_os_str() != path.as_os_str() {
        return Err(TransactionError::Unsafe);
    }
    Ok(())
}
