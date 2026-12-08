//! Restart cleanup for the private assembly containers created before publication.

use super::{StoreError, StoreGuard, missing};
use crate::package_store::{LeafEvidence, leaf};
use noko_fsafe::{Container, FileKind, Identity, Root, StatInfo, SyncMode};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

const PREFIX: &str = ".noko-assembly-checkpoint-";
const ENTRY: &str = "assembly-checkpoint.json";
const MAX_BYTES: u64 = 4096;

#[derive(Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum Role {
    Package,
    Skill,
}

impl Role {
    fn label(self) -> &'static str {
        match self {
            Self::Package => "pkg",
            Self::Skill => "skill",
        }
    }

    pub(super) fn construction_prefix(self, transaction: Uuid) -> String {
        format!(".noko-{}-assembly-build-{transaction}-", self.label())
    }

    pub(super) fn stage_name(self, transaction: Uuid) -> String {
        format!(".noko-{}-stage-{transaction}", self.label())
    }

    fn checkpoint_name(self, transaction: Uuid) -> String {
        format!("{PREFIX}{}-{transaction}.json", self.label())
    }

    fn retired_name(self, transaction: Uuid) -> String {
        format!(".noko-{}-assembly-retired-{transaction}", self.label())
    }
}

#[derive(PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct EntryIdentity {
    device: u64,
    inode: u64,
}

impl From<Identity> for EntryIdentity {
    fn from(identity: Identity) -> Self {
        Self {
            device: identity.dev,
            inode: identity.ino,
        }
    }
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Claim {
    transaction: String,
    role: Role,
    packages: EntryIdentity,
    lock: EntryIdentity,
    container: EntryIdentity,
    construction: String,
}

pub(super) struct Checkpoint {
    claim: Claim,
    transaction: Uuid,
    name: String,
    evidence: LeafEvidence,
}

fn ambiguous() -> StoreError {
    StoreError::AmbiguousPackageTransaction
}

fn canonical_transaction(value: &str) -> Option<Uuid> {
    Uuid::parse_str(value)
        .ok()
        .filter(|id| id.hyphenated().to_string() == value)
}

fn validate_claim(guard: &StoreGuard, claim: &Claim, name: &str) -> Result<Uuid, StoreError> {
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    let id = canonical_transaction(&claim.transaction).ok_or_else(ambiguous)?;
    let suffix = claim
        .construction
        .strip_prefix(&claim.role.construction_prefix(id))
        .ok_or_else(ambiguous)?;
    if suffix.len() != 32
        || !suffix
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        || claim.role.checkpoint_name(id) != name
        || claim.packages != guard.root().identity().into()
        || claim.lock != guard.lock_identity().into()
        || claim.container.device != claim.packages.device
        || claim.container.inode == claim.packages.inode
    {
        return Err(ambiguous());
    }
    Ok(id)
}

fn checkpoint_evidence(root: &Root, name: &str) -> Result<LeafEvidence, StoreError> {
    let before = root.stat_at(name)?;
    if before.info.kind != FileKind::Regular
        || before.info.uid != noko_fsafe::current_euid()
        || before.info.mode & 0o7777 != 0o600
        || before.info.nlink != 1
        || before.info.size > MAX_BYTES
    {
        return Err(ambiguous());
    }
    let evidence = leaf(root, name)?.ok_or_else(ambiguous)?;
    if evidence.stat != before {
        return Err(ambiguous());
    }
    Ok(evidence)
}

fn optional_exact(root: &Root, name: &str) -> Result<Option<StatInfo>, StoreError> {
    let names = root.names_at("")?;
    if names
        .iter()
        .any(|entry| entry != name && entry.eq_ignore_ascii_case(name))
    {
        return Err(ambiguous());
    }
    let present = names.iter().any(|entry| entry == name);
    match root.stat_at(name) {
        Ok(stat) if present => Ok(Some(stat)),
        Err(error) if missing(&error) && !present => Ok(None),
        Err(error) => Err(error.into()),
        Ok(_) => Err(ambiguous()),
    }
}

impl Checkpoint {
    /// Make the target inode durable before moving the private empty container.
    pub(super) fn publish(
        guard: &StoreGuard,
        role: Role,
        transaction: Uuid,
        container: &Container,
        construction: &str,
    ) -> Result<Self, StoreError> {
        let root = guard.root();
        let name = role.checkpoint_name(transaction);
        let claim = Claim {
            transaction: transaction.hyphenated().to_string(),
            role,
            packages: root.identity().into(),
            lock: guard.lock_identity().into(),
            container: container.root().identity().into(),
            construction: construction.to_owned(),
        };
        validate_claim(guard, &claim, &name)?;
        let stat = optional_exact(root, construction)?.ok_or_else(ambiguous)?;
        require_container(root, construction, stat, &claim.container)?;
        if optional_exact(root, &name)?.is_some()
            || optional_exact(root, &role.stage_name(transaction))?.is_some()
            || optional_exact(root, &role.retired_name(transaction))?.is_some()
        {
            return Err(ambiguous());
        }
        let bytes = serde_json::to_vec(&claim).map_err(|_| ambiguous())?;
        container.root().write_atomic(ENTRY, &bytes, 0o600)?;
        let prepared = checkpoint_evidence(container.root(), ENTRY)?;
        container.require_identity()?;
        guard.require_current_lock()?;
        root.rename_exclusive(&format!("{construction}/{ENTRY}"), &name)?;
        container.root().sync_dir(SyncMode::FullBarrier)?;
        root.sync_dir(SyncMode::FullBarrier)?;
        let evidence = checkpoint_evidence(root, &name)?;
        if evidence.stat != prepared.stat || evidence.bytes != bytes {
            return Err(ambiguous());
        }
        Ok(Self {
            claim,
            transaction,
            name,
            evidence,
        })
    }

    fn require_unchanged(&self, guard: &StoreGuard) -> Result<(), StoreError> {
        validate_claim(guard, &self.claim, &self.name)?;
        if checkpoint_evidence(guard.root(), &self.name)? != self.evidence {
            return Err(ambiguous());
        }
        Ok(())
    }

    fn location(&self, guard: &StoreGuard) -> Result<Option<(String, StatInfo)>, StoreError> {
        self.require_unchanged(guard)?;
        let root = guard.root();
        let final_name = self.claim.role.stage_name(self.transaction);
        if optional_exact(root, &self.claim.role.retired_name(self.transaction))?.is_some() {
            return Err(ambiguous());
        }
        let (name, stat) = match (
            optional_exact(root, &self.claim.construction)?,
            optional_exact(root, &final_name)?,
        ) {
            (None, None) => return Ok(None),
            (Some(stat), None) => (self.claim.construction.clone(), stat),
            (None, Some(stat)) => (final_name, stat),
            (Some(_), Some(_)) => return Err(ambiguous()),
        };
        require_container(root, &name, stat, &self.claim.container)?;
        Ok(Some((name, stat)))
    }

    pub(super) fn relinquish(&self, guard: &StoreGuard) -> Result<(), StoreError> {
        self.require_unchanged(guard)?;
        guard.root().unlink_at(&self.name)?;
        guard.root().sync_dir(SyncMode::FullBarrier)?;
        Ok(())
    }

    pub(super) fn retire(&self, guard: &StoreGuard) -> Result<(), StoreError> {
        if let Some((name, stat)) = self.location(guard)? {
            let root = guard.root();
            let construction = &self.claim.construction;
            require_container(root, &name, stat, &self.claim.container)?;
            if name != *construction {
                guard.require_current_lock()?;
                root.rename_exclusive(&name, construction)?;
                if root.stat_at(construction)?.info.identity != stat.info.identity {
                    root.rename_exclusive(construction, &name)?;
                    return Err(ambiguous());
                }
                root.sync_dir(SyncMode::FullBarrier)?;
            }
            let container = Container::open(
                &root.stable_path()?.join(construction),
                &self.claim.role.construction_prefix(self.transaction),
            )?;
            if self.claim.container != container.root().identity().into() {
                return Err(ambiguous());
            }
            self.require_unchanged(guard)?;
            // Each child is removed relative to the verified private descriptor.
            for child in container.root().names_at("")? {
                container.root().remove_sealed_tree(&child)?;
            }
            container.destroy()?;
            root.sync_dir(SyncMode::FullBarrier)?;
        }
        self.relinquish(guard)
    }
}

fn require_container(
    root: &Root,
    name: &str,
    stat: StatInfo,
    identity: &EntryIdentity,
) -> Result<(), StoreError> {
    let info = stat.info;
    if info.kind != FileKind::Directory
        || info.uid != noko_fsafe::current_euid()
        || info.mode & 0o7777 != 0o700
        || *identity != info.identity.into()
        || root.open_dir(name)?.identity() != info.identity
        || optional_exact(root, name)? != Some(stat)
    {
        return Err(ambiguous());
    }
    Ok(())
}

fn checkpoint_name(name: &str) -> bool {
    let Some(role_and_id) = name
        .strip_prefix(PREFIX)
        .and_then(|suffix| suffix.strip_suffix(".json"))
    else {
        return false;
    };
    ["pkg-", "skill-"].iter().any(|role| {
        role_and_id
            .strip_prefix(role)
            .and_then(canonical_transaction)
            .is_some()
    })
}

/// Recover only after the package transaction and Preparing-candidate path finished.
pub(in crate::package_store) fn recover(guard: &StoreGuard) -> Result<(), StoreError> {
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    let root = guard.root();
    let mut checkpoints = Vec::new();
    for name in root
        .names_at("")?
        .into_iter()
        .filter(|name| checkpoint_name(name))
    {
        let evidence = checkpoint_evidence(root, &name)?;
        let claim = serde_json::from_slice(&evidence.bytes).map_err(|_| ambiguous())?;
        let transaction = validate_claim(guard, &claim, &name)?;
        let checkpoint = Checkpoint {
            claim,
            transaction,
            name,
            evidence,
        };
        checkpoint.location(guard)?;
        checkpoints.push(checkpoint);
    }
    for checkpoint in checkpoints {
        checkpoint.retire(guard)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        install_plan::PlanError,
        integrity::inspect_package,
        manifest::INTEGRITY_FORMAT,
        materialize,
        package_store::{InstallSource, OperationOptions, PackageStore, StoreConfig},
        scanner::ContainerRequest,
        skills::SkillScope,
    };
    use std::{fs, path::Path, process::Command};

    const CHILD_MARKER: &str = ".noko-test-stop-during-assembly";
    const STOPPED: i32 = 73;

    fn public_store(base: &Path) -> PackageStore<'_> {
        PackageStore::new(
            StoreConfig::new(base.join(".noko")),
            SkillScope::Project {
                working_directory: base,
            },
        )
    }

    #[test]
    fn assembly_writer_child() {
        let base = std::env::current_dir().unwrap();
        if !base.join(CHILD_MARKER).is_file() {
            return;
        }
        let source = base.join("source");
        fs::create_dir_all(source.join("recipe")).unwrap();
        fs::write(source.join("recipe/AGENTS.md"), b"# Package recipe").unwrap();
        fs::write(
            source.join("workflow.json"),
            br#"{"id":"fixture","nodes":[]}"#,
        )
        .unwrap();
        let manifest = source.join("noko-package.json");
        let mut metadata = serde_json::json!({
            "name": "fixture",
            "version": "1.0.0",
            "workflow": "workflow.json",
            "skills": [{"vendor": "agents", "name": "rules", "sourcePath": "recipe/AGENTS.md"}],
            "integrity": {
                "algorithm": "sha256",
                "format": INTEGRITY_FORMAT,
                "digest": format!("sha256:{}", "0".repeat(64))
            }
        });
        fs::write(&manifest, serde_json::to_vec(&metadata).unwrap()).unwrap();
        metadata["integrity"]["digest"] = inspect_package(&source).unwrap().digest().into();
        fs::write(&manifest, serde_json::to_vec(&metadata).unwrap()).unwrap();
        let input = materialize::source(&source, &base, None).unwrap();
        let result = public_store(&base).install(
            &[InstallSource {
                materialized: &input,
                expected_digest: input.inspection().digest(),
                branch: None,
            }],
            OperationOptions {
                container: ContainerRequest::Docker,
                ..OperationOptions::default()
            },
            |runtime| {
                assert_eq!(runtime, "docker");
                std::process::exit(STOPPED);
            },
        );
        panic!("fixture missed the staged scanner boundary: {result:?}");
    }

    #[test]
    fn public_writer_reclaims_partial_assembly_after_process_exit() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        fs::write(base.join(CHILD_MARKER), b"").unwrap();
        let module = module_path!().split_once("::").unwrap().1;
        let child = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", &format!("{module}::assembly_writer_child")])
            .current_dir(&base)
            .output()
            .unwrap();
        assert_eq!(
            child.status.code(),
            Some(STOPPED),
            "{}{}",
            String::from_utf8_lossy(&child.stdout),
            String::from_utf8_lossy(&child.stderr)
        );

        let packages = base.join(".noko/packages");
        let root = Root::open(&packages, true, None).unwrap();
        let names = root.names_at("").unwrap();
        let claims: Vec<_> = names.iter().filter(|name| checkpoint_name(name)).collect();
        assert_eq!(claims.len(), 2);
        assert!(!names.iter().any(|name| name.starts_with(".pkg-txn")));
        let package = names
            .iter()
            .find(|name| name.starts_with(".noko-pkg-stage-"))
            .unwrap();
        let skill = names
            .iter()
            .find(|name| name.starts_with(".noko-skill-stage-"))
            .unwrap();
        assert!(
            packages
                .join(package)
                .join("fixture/workflow.json")
                .is_file()
        );
        assert!(root.names_at(skill).unwrap().is_empty());

        let foreign = Role::Package.stage_name(Uuid::new_v4());
        root.mkdir_at(&foreign, 0o700).unwrap();
        let foreign_root = root.open_dir(&foreign).unwrap();
        foreign_root
            .write_atomic("unrelated", b"preserve", 0o600)
            .unwrap();
        let sentinel = foreign_root.stat_at("unrelated").unwrap();
        let store = public_store(&base);
        for _ in 0..2 {
            assert!(matches!(
                store.remove("absent"),
                Err(StoreError::Plan(PlanError::Invalid(name))) if name == "absent"
            ));
            for name in claims.iter().copied().chain([package, skill]) {
                assert!(!packages.join(name).exists(), "left owned stage {name}");
            }
            assert_eq!(
                root.open_dir(&foreign).unwrap().identity(),
                foreign_root.identity()
            );
            assert_eq!(foreign_root.stat_at("unrelated").unwrap(), sentinel);
            assert_eq!(
                foreign_root.read_file("unrelated", 32).unwrap(),
                b"preserve"
            );
            assert!(!packages.join("fixture").exists());
            assert!(!base.join(".noko/noko-lock.json").exists());
            assert!(!base.join(".agents/skills/rules/AGENTS.md").exists());
        }
    }

    #[test]
    fn recovery_preserves_a_different_inode_at_the_recorded_stage_path() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let packages = base.join(".noko/packages");
        fs::create_dir_all(&packages).unwrap();
        let guard = StoreGuard::exclusive(Root::open(&packages, true, None).unwrap()).unwrap();
        let root = guard.root();
        let role = Role::Package;
        let id = Uuid::new_v4();
        let container = Container::create(&packages, &role.construction_prefix(id)).unwrap();
        let construction = container.path().file_name().unwrap().to_str().unwrap();
        let checkpoint = Checkpoint::publish(&guard, role, id, &container, construction).unwrap();
        let stage = role.stage_name(id);
        root.rename_exclusive(construction, &stage).unwrap();
        container
            .root()
            .write_atomic("data", b"same", 0o600)
            .unwrap();
        let moved = "foreign-location";
        root.rename_exclusive(&stage, moved).unwrap();
        root.mkdir_at(&stage, 0o700).unwrap();
        let replacement = root.open_dir(&stage).unwrap();
        replacement.write_atomic("data", b"same", 0o600).unwrap();
        let claimed_identity = container.root().identity();
        let replacement_identity = replacement.identity();
        drop(guard);

        let store = public_store(&base);
        assert!(matches!(
            store.remove("absent"),
            Err(StoreError::AmbiguousPackageTransaction)
        ));
        let root = Root::open(&packages, true, None).unwrap();
        assert_eq!(root.open_dir(moved).unwrap().identity(), claimed_identity);
        assert_eq!(
            root.open_dir(&stage).unwrap().identity(),
            replacement_identity
        );
        assert_eq!(
            root.read_file(&format!("{stage}/data"), 32).unwrap(),
            b"same"
        );
        assert_eq!(
            root.read_file(&format!("{moved}/data"), 32).unwrap(),
            b"same"
        );
        assert_eq!(
            checkpoint_evidence(&root, &checkpoint.name).unwrap(),
            checkpoint.evidence
        );
    }
}
