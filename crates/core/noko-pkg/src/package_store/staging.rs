//! Prepare validated package and skill artifacts without publishing live state.

pub(super) mod assembly_checkpoint;

use self::assembly_checkpoint::{Checkpoint, Role};
use super::{LockSnapshot, StoreError, missing, pending, snapshot};
use crate::{
    install_plan::{Candidate, InstallPlan},
    integrity::inspect_pinned_package,
    pkgtxn::{AssemblyAuthority, AssemblyInput},
    skills::{self, SkillError, SkillProjection, SkillScope, SkillTargetSnapshot},
    store_lock::StoreGuard,
    txn_target_digest,
};
use noko_fsafe::Root;
use std::path::PathBuf;

/// Prepared package tree and detached receipt, awaiting durable publication.
#[derive(Debug)]
pub struct StagedPackage {
    pub name: String,
    pub stage_path: String,
    pub live_path: String,
    pub before_digest: Option<String>,
    pub after_digest: String,
    pub receipt: crate::installed::AdmissionReceiptPublication,
}

/// A projection and its preflight evidence. The durable coordinator must map
/// this destination to an independently trusted root before using a journal.
#[derive(Debug)]
pub struct StagedSkill {
    pub destination: PathBuf,
    pub stage_path: String,
    pub before: crate::skills::SkillTargetSnapshot,
    pub(crate) digest: String,
}

#[derive(Debug)]
pub struct StagedBatch {
    pub transaction_id: uuid::Uuid,
    pub packages: Vec<StagedPackage>,
    pub skills: Vec<StagedSkill>,
    pub scans: Vec<crate::scanner::CheckResult>,
    pub(crate) assembly: Option<AssemblyAuthority>,
}

/// Policy and destination settings applied to every source in a staged batch.
#[derive(Debug, Clone, Copy)]
pub struct StageOptions<'a> {
    pub skill_scope: crate::skills::SkillScope<'a>,
    pub overwrite: bool,
    pub scan_mode: crate::scanner::Mode,
    pub container: crate::scanner::ContainerRequest,
}

/// Select whether candidates are planned against the current lock or replay it exactly.
#[derive(Debug, Clone, Copy)]
pub enum StageMode {
    Upsert,
    LockedReplay,
    SelectedLockedReplay,
}

/// The captured lock, independently verified candidate provenance, and matching materializations.
pub struct StageInput<'a> {
    pub snapshot: &'a LockSnapshot,
    pub plan: &'a InstallPlan,
    pub candidates: &'a [Candidate<'a>],
    pub sources: &'a [&'a crate::materialize::Materialized],
    pub mode: StageMode,
}

pub(super) fn validate_plan(input: &StageInput<'_>) -> Result<(), StoreError> {
    let actual = match input.mode {
        StageMode::Upsert => input
            .snapshot
            .plan_upsert_retaining(input.candidates, &input.plan.retained_registries)?,
        StageMode::LockedReplay => input.snapshot.plan_ci(input.candidates)?,
        StageMode::SelectedLockedReplay => {
            let names: Vec<_> = input
                .plan
                .changes
                .iter()
                .map(|change| match change {
                    crate::install_plan::Change::Upsert(name) => Ok(name.clone()),
                    _ => Err(StoreError::InvalidLock),
                })
                .collect::<Result<_, _>>()?;
            crate::install_plan::plan_ci_selected_set(
                input
                    .snapshot
                    .selected_bytes
                    .as_deref()
                    .ok_or(StoreError::InvalidLock)?,
                input.candidates,
                &names,
            )?
        }
    };
    let proposed = input.plan;
    if actual.lock != proposed.lock
        || actual.lock_bytes != proposed.lock_bytes
        || actual.dependencies != proposed.dependencies
        || actual.order != proposed.order
        || actual.changes != proposed.changes
    {
        return Err(StoreError::InvalidLock);
    }
    if input.candidates.len() != input.sources.len()
        || input.candidates.iter().any(|candidate| {
            input
                .sources
                .iter()
                .filter(|source| {
                    std::ptr::eq(candidate.inspection, source.inspection())
                        && candidate.source == *source.source()
                })
                .count()
                != 1
        })
    {
        return Err(StoreError::InvalidLock);
    }
    Ok(())
}

struct OwnedStage {
    container: noko_fsafe::Container,
    name: String,
    checkpoint: Option<Checkpoint>,
}

impl OwnedStage {
    fn create(guard: &StoreGuard, role: Role, id: uuid::Uuid) -> Result<Self, StoreError> {
        let root = guard.root();
        let container =
            noko_fsafe::Container::create(&root.stable_path()?, &role.construction_prefix(id))?;
        let old_name = container
            .path()
            .file_name()
            .and_then(|name| name.to_str())
            .ok_or(StoreError::Changed)?
            .to_owned();
        let checkpoint = match Checkpoint::publish(guard, role, id, &container, &old_name) {
            Ok(checkpoint) => checkpoint,
            Err(error) => return with_cleanup(Err(error), container.destroy().map_err(Into::into)),
        };
        let owned = Self {
            container,
            name: role.stage_name(id),
            checkpoint: Some(checkpoint),
        };
        let ready = (|| {
            guard.require_current_lock()?;
            owned.container.require_identity()?;
            root.rename_exclusive(&old_name, &owned.name)?;
            root.sync_dir(noko_fsafe::SyncMode::FullBarrier)?;
            owned.require_identity(root)
        })();
        if let Err(error) = ready {
            return with_cleanup(Err(error), owned.destroy(guard));
        }
        Ok(owned)
    }

    fn require_identity(&self, root: &Root) -> Result<(), StoreError> {
        if root.open_dir(&self.name)?.identity() != self.container.root().identity() {
            return Err(StoreError::Changed);
        }
        Ok(())
    }

    fn capture(&self, root: &Root) -> Result<AssemblyInput, StoreError> {
        self.require_identity(root)?;
        let stat = root.stat_at(&self.name)?;
        let identity = self.container.root().identity();
        if stat.info.identity != identity
            || stat.info.kind != noko_fsafe::FileKind::Directory
            || stat.info.uid != noko_fsafe::current_euid()
            || stat.info.mode & 0o7777 != 0o700
        {
            return Err(StoreError::Changed);
        }
        self.container
            .root()
            .sync_dir(noko_fsafe::SyncMode::FullBarrier)?;
        let digest = checked_digest(root, &self.name)?;
        self.require_identity(root)?;
        if root.stat_at(&self.name)? != stat {
            return Err(StoreError::Changed);
        }
        Ok(AssemblyInput {
            device: identity.dev,
            inode: identity.ino,
            digest,
        })
    }

    fn relinquish_checkpoint(&mut self, guard: &StoreGuard) -> Result<(), StoreError> {
        if let Some(checkpoint) = &self.checkpoint {
            checkpoint.relinquish(guard)?;
            self.checkpoint = None;
        }
        Ok(())
    }

    fn destroy(self, guard: &StoreGuard) -> Result<(), StoreError> {
        if let Some(checkpoint) = &self.checkpoint {
            return checkpoint.retire(guard);
        }
        let root = guard.root();
        match root.stat_at(&self.name) {
            Err(error) if missing(&error) => Ok(()),
            Ok(_) => {
                self.require_identity(root)?;
                root.remove_sealed_tree(&self.name)?;
                root.sync_dir(noko_fsafe::SyncMode::FullBarrier)?;
                Ok(())
            }
            Err(error) => Err(error.into()),
        }
    }
}

pub(super) struct OwnedBatch {
    pub(super) batch: StagedBatch,
    unchanged_skills: Vec<SkillTargetSnapshot>,
    package: OwnedStage,
    skills: Option<OwnedStage>,
}

impl OwnedBatch {
    pub(super) fn require_unchanged_skills(&self) -> Result<(), StoreError> {
        for snapshot in &self.unchanged_skills {
            snapshot.require_unchanged()?;
        }
        Ok(())
    }

    /// Once a journal exists, only journal recovery decides which artifacts survive.
    pub(super) fn finish<T>(
        self,
        guard: &StoreGuard,
        result: Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        if pending(guard)? {
            return result;
        }
        cleanup(guard, self.package, self.skills, result)
    }
}

fn cleanup<T>(
    guard: &StoreGuard,
    package: OwnedStage,
    skills: Option<OwnedStage>,
    result: Result<T, StoreError>,
) -> Result<T, StoreError> {
    let skill_result = skills.map_or(Ok(()), |stage| stage.destroy(guard));
    let package_result = package.destroy(guard);
    with_cleanup(result, skill_result.and(package_result))
}

fn with_cleanup<T>(
    result: Result<T, StoreError>,
    cleanup_result: Result<(), StoreError>,
) -> Result<T, StoreError> {
    match (result, cleanup_result) {
        (result, Ok(())) => result,
        (Ok(_), Err(cleanup)) => Err(cleanup),
        (Err(operation), Err(cleanup)) => Err(StoreError::Cleanup {
            operation: Box::new(operation),
            cleanup: Box::new(cleanup),
        }),
    }
}

/// Stage an entire validated upsert set. The caller authorizes the operation
/// and obtains a plan before calling; all sources and targets are checked
/// before the first staging directory is created. No live target is changed.
pub fn stage_upserts(
    scope: &Root,
    guard: &StoreGuard,
    input: &StageInput<'_>,
    options: StageOptions<'_>,
    available: impl FnMut(&str) -> bool,
) -> Result<StagedBatch, StoreError> {
    stage_upserts_with_lock_root(scope, scope, guard, input, options, available)
}

/// Stage against an explicitly pinned administrative lockfile root.
pub fn stage_upserts_with_lock_root(
    scope: &Root,
    lockfile_root: &Root,
    guard: &StoreGuard,
    input: &StageInput<'_>,
    options: StageOptions<'_>,
    available: impl FnMut(&str) -> bool,
) -> Result<StagedBatch, StoreError> {
    let mut owned = stage_owned(scope, lockfile_root, guard, input, options, available)?;
    // The low-level API hands these live scratch roots to the caller.
    let relinquished = (|| {
        if let Some(stage) = &mut owned.skills {
            stage.relinquish_checkpoint(guard)?;
        }
        owned.package.relinquish_checkpoint(guard)
    })();
    if let Err(error) = relinquished {
        return owned.finish(guard, Err(error));
    }
    Ok(owned.batch)
}

pub(super) fn stage_owned(
    scope: &Root,
    lockfile_root: &Root,
    guard: &StoreGuard,
    input: &StageInput<'_>,
    options: StageOptions<'_>,
    mut available: impl FnMut(&str) -> bool,
) -> Result<OwnedBatch, StoreError> {
    use crate::{index::package_filesystem_key, install_plan::Change, scanner};
    use std::collections::BTreeSet;
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    if scope.open_dir("packages")?.identity() != guard.root().identity() || pending(guard)? {
        return Err(StoreError::Changed);
    }
    if snapshot(lockfile_root)? != *input.snapshot {
        return Err(StoreError::Changed);
    }
    validate_plan(input)?;
    let plan = input.plan;
    let sources = input.sources;
    let expected: BTreeSet<&str> = plan
        .changes
        .iter()
        .filter_map(|change| match change {
            Change::Upsert(name) => Some(name.as_str()),
            Change::Remove(_) => None,
        })
        .collect();
    if expected.len() != sources.len() || expected.len() != plan.changes.len() {
        return Err(StoreError::InvalidLock);
    }
    let mut seen = BTreeSet::new();
    let mut prepared = Vec::new();
    let mut projections = Vec::new();
    for source in sources {
        let root = Root::open(source.root(), true, None)?;
        let inspection = inspect_pinned_package(&root)?;
        let manifests = inspection.manifests();
        let name = manifests
            .workflow
            .as_ref()
            .map(|(_, value)| value.name.as_str())
            .or_else(|| manifests.plugin.as_ref().map(|value| value.id.as_str()))
            .ok_or(StoreError::InvalidLock)?;
        let entry = plan
            .lock
            .packages
            .get(name)
            .ok_or(StoreError::InvalidLock)?;
        if !expected.contains(name)
            || !seen.insert(name.to_owned())
            || entry.source != *source.source()
            || source
                .registry_id()
                .is_some_and(|id| entry.registry.as_deref() != Some(id))
            || entry.trusted_digest()? != inspection.digest()
            || source.inspection().digest() != inspection.digest()
            || inspection.declared_checksum_matches() == Some(false)
            || !inspection.action_payloads_covered()
        {
            return Err(StoreError::InvalidLock);
        }
        let key = package_filesystem_key(name);
        if !noko_fsafe::valid_component(key.as_bytes()) {
            return Err(StoreError::InvalidLock);
        }
        if let Some((_, workflow)) = &manifests.workflow {
            projections.extend(
                skills::plan_skill_projections(&root, workflow, options.skill_scope)?
                    .into_iter()
                    .map(|projection| (prepared.len(), projection)),
            );
        }
        let before_digest = txn_target_digest::observe_target(guard.root(), &key)
            .map_err(|_| StoreError::Changed)?;
        prepared.push((name.to_owned(), key, root, before_digest));
    }
    let mut targets = skills::preflight_skill_projections(
        projections.iter().map(|(_, projection)| projection),
        true,
    )?;
    let prior_lock = input.snapshot.decoded_or_default()?;
    guard.require_current_lock()?;
    let transaction_id = uuid::Uuid::new_v4();
    let package_container = OwnedStage::create(guard, Role::Package, transaction_id)?;
    let package_stage = package_container.name.clone();
    let skill_container = if projections.is_empty() {
        None
    } else {
        match OwnedStage::create(guard, Role::Skill, transaction_id) {
            Ok(container) => Some(container),
            Err(error) => {
                return cleanup(guard, package_container, None, Err(error));
            }
        }
    };
    let skill_stage = skill_container
        .as_ref()
        .map_or("", |container| &container.name)
        .to_owned();
    let result = (|| {
        let mut packages = Vec::new();
        let mut scans = Vec::new();
        let mut copied_projections = Vec::new();
        let mut copied_roots = Vec::new();
        for (name, key, root, before_digest) in &prepared {
            let stage_path = format!("{package_stage}/{key}");
            root.copy_tree("", guard.root(), &stage_path)?;
            let stage = guard.root().open_dir(&stage_path)?;
            let checked = inspect_pinned_package(&stage)?;
            let entry = plan
                .lock
                .packages
                .get(name)
                .ok_or(StoreError::InvalidLock)?;
            if checked.digest() != entry.trusted_digest()?
                || inspect_pinned_package(root)?.digest() != checked.digest()
            {
                return Err(StoreError::Changed);
            }
            scans.push(scanner::check(
                &stage,
                options.scan_mode,
                options.container,
                &mut available,
            )?);
            if inspect_pinned_package(&stage)?.digest() != checked.digest() {
                return Err(StoreError::Changed);
            }
            guard
                .root()
                .sync_tree(&stage_path, noko_fsafe::SyncMode::FullBarrier)?;
            let receipt =
                crate::installed::capture_admission_receipt(guard, lockfile_root, &stage, entry)?;
            if let Some((_, workflow)) = &checked.manifests().workflow {
                copied_projections.extend(
                    skills::plan_skill_projections(&stage, workflow, options.skill_scope)?
                        .into_iter()
                        .map(|projection| (copied_roots.len(), projection)),
                );
            }
            copied_roots.push(stage);
            packages.push(StagedPackage {
                name: name.clone(),
                stage_path,
                live_path: key.clone(),
                before_digest: before_digest.clone(),
                after_digest: checked.digest().to_owned(),
                receipt,
            });
        }
        if !projections
            .iter()
            .zip(&copied_projections)
            .all(|(original, copied)| {
                original.0 == copied.0 && same_projection(&original.1, &copied.1)
            })
            || projections.len() != copied_projections.len()
        {
            return Err(StoreError::Changed);
        }
        let mut staged_skills = Vec::new();
        let mut unchanged_skills = Vec::new();
        if !copied_projections.is_empty() {
            let stage_parent = guard.root().open_dir(&skill_stage)?;
            for (index, (source_index, projection)) in copied_projections.iter().enumerate() {
                let position = targets
                    .iter()
                    .position(|target| target.destination() == projection.destination())
                    .ok_or(StoreError::Changed)?;
                let before = targets.remove(position);
                before.require_unchanged()?;
                let relative = skills::stage_skill_projection(
                    projection,
                    &copied_roots[*source_index],
                    &stage_parent,
                    &format!("slot-{index}"),
                )?;
                if before.entry().is_some() && !options.overwrite {
                    let occupied =
                        || SkillError::DestinationExists(projection.destination().into());
                    let entry = prior_lock
                        .packages
                        .get(&prepared[*source_index].0)
                        .ok_or_else(occupied)?;
                    let existing = crate::installed::verify_live_admission_receipt(
                        guard,
                        lockfile_root,
                        entry,
                    )?
                    .ok_or_else(occupied)?;
                    let proof = SkillProof {
                        existing: &existing,
                        expected_digest: entry.trusted_digest()?,
                        projection,
                        target: &before,
                        stage_parent: &stage_parent,
                        desired: &relative,
                        scope: options.skill_scope,
                    };
                    if !proof.unchanged(&format!("prior-{index}"))? {
                        return Err(occupied().into());
                    }
                    unchanged_skills.push(before);
                    continue;
                }
                let digest = checked_digest(&stage_parent, &relative)?;
                staged_skills.push(StagedSkill {
                    digest,
                    destination: projection.destination().to_owned(),
                    stage_path: format!("{skill_stage}/{relative}"),
                    before,
                });
            }
        }
        guard.require_current_lock()?;
        guard.root().sync_dir(noko_fsafe::SyncMode::FullBarrier)?;
        package_container.require_identity(guard.root())?;
        if let Some(container) = &skill_container {
            container.require_identity(guard.root())?;
        }
        if snapshot(lockfile_root)? != *input.snapshot {
            return Err(StoreError::Changed);
        }
        Ok((
            StagedBatch {
                assembly: Some(AssemblyAuthority {
                    package: package_container.capture(guard.root())?,
                    skills: skill_container
                        .as_ref()
                        .map(|stage| stage.capture(guard.root()))
                        .transpose()?,
                    retiring: false,
                }),
                transaction_id,
                packages,
                skills: staged_skills,
                scans,
            },
            unchanged_skills,
        ))
    })();
    match result {
        Ok((batch, unchanged_skills)) => Ok(OwnedBatch {
            batch,
            unchanged_skills,
            package: package_container,
            skills: skill_container,
        }),
        Err(error) => cleanup(guard, package_container, skill_container, Err(error)),
    }
}

fn same_projection(left: &SkillProjection, right: &SkillProjection) -> bool {
    same_target(left, right) && left.source() == right.source()
}

fn same_target(left: &SkillProjection, right: &SkillProjection) -> bool {
    left.vendor() == right.vendor()
        && left.name() == right.name()
        && left.kind() == right.kind()
        && left.destination() == right.destination()
}

struct SkillProof<'a> {
    existing: &'a Root,
    expected_digest: &'a str,
    projection: &'a SkillProjection,
    target: &'a SkillTargetSnapshot,
    stage_parent: &'a Root,
    desired: &'a str,
    scope: SkillScope<'a>,
}

impl SkillProof<'_> {
    fn unchanged(&self, prior_slot: &str) -> Result<bool, StoreError> {
        let destination = self.target.destination();
        let parent = Root::open(destination.parent().ok_or(StoreError::Changed)?, true, None)?;
        let leaf = destination
            .file_name()
            .and_then(|leaf| leaf.to_str())
            .ok_or(StoreError::Changed)?;
        let live_stat = parent.stat_at(leaf)?;
        if Some(live_stat) != self.target.entry() {
            return Err(StoreError::Changed);
        }
        let inspection = inspect_pinned_package(self.existing)?;
        if inspection.digest() != self.expected_digest {
            return Err(StoreError::Changed);
        }
        let Some((_, manifest)) = &inspection.manifests().workflow else {
            return Ok(false);
        };
        let previous = skills::plan_skill_projections(self.existing, manifest, self.scope)?;
        let Some(previous) = previous
            .iter()
            .find(|old| same_target(old, self.projection))
        else {
            return Ok(false);
        };
        let prior =
            skills::stage_skill_projection(previous, self.existing, self.stage_parent, prior_slot)?;
        let metadata_matches = [&prior, self.desired]
            .into_iter()
            .map(|slot| self.stage_parent.stat_at(slot))
            .try_fold(true, |matches, stat| {
                let info = stat?.info;
                Ok::<_, noko_fsafe::FsafeError>(
                    matches
                        && info.kind == live_stat.info.kind
                        && info.uid == live_stat.info.uid
                        && info.mode & 0o7777 == live_stat.info.mode & 0o7777,
                )
            })?;
        let live = checked_digest(&parent, leaf)?;
        let prior = checked_digest(self.stage_parent, &prior)?;
        let desired = checked_digest(self.stage_parent, self.desired)?;
        self.target.require_unchanged()?;
        if inspect_pinned_package(self.existing)?.digest() != inspection.digest() {
            return Err(StoreError::Changed);
        }
        Ok(metadata_matches && live == prior && live == desired)
    }
}

fn checked_digest(parent: &Root, leaf: &str) -> Result<String, StoreError> {
    txn_target_digest::observe_target(parent, leaf)
        .map_err(|_| StoreError::Changed)?
        .ok_or(StoreError::Changed)
}
