//! Authenticated package transaction records. Filesystem operations belong to the coordinator.
use std::collections::HashSet;
use std::path::{Component, Path};

use serde::{Deserialize, Serialize};

pub(crate) const JOURNAL_NAME: &str = ".pkg-txn.json";
const RECEIPTS: &str = ".pkg-admissions";

#[derive(Debug, thiserror::Error)]
pub(crate) enum JournalError {
    #[error("ambiguous package transaction: {0}")]
    Invalid(&'static str),
    #[error("invalid package transaction JSON: {0}")]
    Json(#[from] serde_json::Error),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum Phase {
    Preparing,
    ApplyingTrees,
    CommittingLock,
    SyncingDb,
    Committed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum TargetKind {
    Package,
    Skill,
    Receipt,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum LockSelector {
    Canonical,
    Legacy,
}

/// A claimed binding that must be checked against independently pinned authority.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct LockAuthority {
    pub root: String,
    pub selector: LockSelector,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub legacy_source_digest: Option<String>,
}

/// Claimed descriptor authority under the journal checksum, checked on restart.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct DirectoryBinding {
    pub path: String,
    pub device: u64,
    pub inode: u64,
}

/// Identity of the persistent store flock that serialized journal creation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct FlockBinding {
    pub device: u64,
    pub inode: u64,
}

/// Exact opened parents in the same order as the transaction's typed targets.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct FlatAuthority {
    pub scope: DirectoryBinding,
    pub lock: DirectoryBinding,
    pub persistent_lock: FlockBinding,
    pub target_parents: Vec<DirectoryBinding>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preparation: Option<PreparationAuthority>,
}

/// Identity captured by the writer while it still owns the staged artifact.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ArtifactBinding {
    pub device: u64,
    pub inode: u64,
}

/// Scratch that a fully staged Preparing record may reclaim before tree application.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct PreparationAuthority {
    pub stages: Vec<Option<ArtifactBinding>>,
    pub staged_lock: ArtifactBinding,
    pub backup_lock: Option<ArtifactBinding>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct Target {
    pub kind: TargetKind,
    pub live_path: String,
    pub backup_path: String,
    pub before_digest: Option<String>,
    pub after_digest: Option<String>,
}

/// Exact owner-private source directory measured after assembly completes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct AssemblyInput {
    pub device: u64,
    pub inode: u64,
    pub digest: String,
}

/// The verified package recipe remains available until target retirement finishes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct AssemblyAuthority {
    pub package: AssemblyInput,
    pub skills: Option<AssemblyInput>,
    pub retiring: bool,
}

/// Durable identity and destination of a prepared package database sync.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DbSyncIntent {
    pub sync_tx_id: String,
    pub target_db_authority_id: String,
    pub target_db_path: String,
    pub intent_digest: String,
    pub store_scope: String,
    pub canonical_store_root: String,
    pub after_lock_digest: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct Record {
    pub transaction_id: String,
    pub phase: Phase,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub db_sync_intent: Option<DbSyncIntent>,
    pub lock_changed: bool,
    pub before_lock_digest: Option<String>,
    pub after_lock_digest: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lock_authority: Option<LockAuthority>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub flat_authority: Option<FlatAuthority>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub assembly: Option<AssemblyAuthority>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_retirement: Option<crate::txn_retirement::EntrySeals>,
    pub targets: Vec<Target>,
}

impl Record {
    pub(crate) fn assembly_retiring(&self) -> bool {
        self.assembly
            .as_ref()
            .is_some_and(|assembly| assembly.retiring)
    }
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Envelope {
    schema_version: u8,
    digest: String,
    record: Record,
}

pub(crate) fn digest(bytes: &[u8]) -> String {
    use std::fmt::Write;
    let mut out = String::from("sha256:");
    for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
        let _ = write!(out, "{byte:02x}");
    }
    out
}

fn valid_digest(value: &str) -> bool {
    value.strip_prefix("sha256:").is_some_and(|hex| {
        hex.len() == 64
            && hex
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    })
}

fn safe_path(path: &str) -> bool {
    !path.is_empty()
        && !path.contains('\\')
        && Path::new(path)
            .components()
            .all(|c| matches!(c, Component::Normal(_)))
        && !path
            .split('/')
            .any(|s| s.is_empty() || s == "." || s == "..")
}

fn normalized_absolute_root(root: &str) -> bool {
    root == "/"
        || (root.starts_with('/')
            && !root.contains('\\')
            && root[1..]
                .split('/')
                .all(|part| !part.is_empty() && part != "." && part != ".."))
}

fn receipt_live_path(path: &str) -> bool {
    fn package_component(value: &str) -> bool {
        fn first_byte(byte: u8) -> bool {
            byte.is_ascii_lowercase() || byte.is_ascii_digit()
        }
        value.len() <= 80
            && value.bytes().next().is_some_and(first_byte)
            && value
                .bytes()
                .all(|byte| first_byte(byte) || b"._-".contains(&byte))
    }

    let mut parts = path.split('/');
    if parts.next() != Some("packages") || parts.next() != Some(RECEIPTS) {
        return false;
    }
    let Some(key) = parts.next().and_then(|leaf| leaf.strip_suffix(".json")) else {
        return false;
    };
    if parts.next().is_some() {
        return false;
    }
    if let Some(scoped) = key.strip_prefix("%40") {
        scoped
            .split_once("%2F")
            .is_some_and(|(scope, name)| package_component(scope) && package_component(name))
    } else {
        package_component(key)
    }
}

/// Validate paths against a caller-owned authorization set before any filesystem action.
pub(crate) fn validate(
    record: &Record,
    authorized_live_paths: &HashSet<String>,
) -> Result<(), JournalError> {
    let id = uuid::Uuid::parse_str(&record.transaction_id)
        .map_err(|_| JournalError::Invalid("invalid transaction id"))?;
    if id.to_string() != record.transaction_id {
        return Err(JournalError::Invalid("noncanonical transaction id"));
    }
    let before = record.before_lock_digest.as_deref();
    let after = record.after_lock_digest.as_str();
    if record.lock_authority.as_ref().is_some_and(|authority| {
        !normalized_absolute_root(&authority.root)
            || (authority.selector == LockSelector::Legacy && record.lock_changed)
            || authority
                .legacy_source_digest
                .as_deref()
                .is_some_and(|legacy| {
                    authority.selector != LockSelector::Canonical
                        || before.is_some()
                        || !valid_digest(legacy)
                })
    }) {
        return Err(JournalError::Invalid("invalid lock authority binding"));
    }
    if let Some(flat) = &record.flat_authority {
        let valid_parent = |binding: &DirectoryBinding| {
            binding.inode != 0 && normalized_absolute_root(&binding.path)
        };
        if record
            .lock_authority
            .as_ref()
            .map(|lock| lock.root.as_str())
            != Some(flat.lock.path.as_str())
            || flat.persistent_lock.inode == 0
            || flat.target_parents.len() != record.targets.len()
            || !valid_parent(&flat.scope)
            || !valid_parent(&flat.lock)
            || !flat.target_parents.iter().all(valid_parent)
        {
            return Err(JournalError::Invalid("invalid flat authority binding"));
        }
        if let Some(preparation) = &flat.preparation {
            let matches_parent = |binding: ArtifactBinding, parent: &DirectoryBinding| {
                binding.inode != 0 && binding.device == parent.device
            };
            if record.phase != Phase::Preparing
                || preparation.stages.len() != record.targets.len()
                || !matches_parent(preparation.staged_lock, &flat.lock)
                || preparation.backup_lock.is_some() != before.is_some()
                || preparation.backup_lock.is_some_and(|binding| {
                    !matches_parent(binding, &flat.lock) || binding == preparation.staged_lock
                })
                || preparation
                    .stages
                    .iter()
                    .zip(&flat.target_parents)
                    .zip(&record.targets)
                    .any(|((stage, parent), target)| {
                        stage.is_some() != target.after_digest.is_some()
                            || stage.is_some_and(|binding| !matches_parent(binding, parent))
                    })
            {
                return Err(JournalError::Invalid("invalid preparation authority"));
            }
        }
    }
    if record.target_retirement.as_ref().is_some_and(|entries| {
        record.flat_authority.is_none()
            || entries.len() > record.targets.len().saturating_mul(3)
            || entries.values().any(|entry| entry.inode == 0)
    }) {
        return Err(JournalError::Invalid("invalid target retirement evidence"));
    }
    if let Some(assembly) = &record.assembly {
        let valid_input = |input: &AssemblyInput| input.inode != 0 && valid_digest(&input.digest);
        if record.flat_authority.is_none()
            || !record
                .targets
                .iter()
                .any(|target| target.kind == TargetKind::Package && target.after_digest.is_some())
            || !valid_input(&assembly.package)
            || assembly.skills.as_ref().is_some_and(|input| {
                !valid_input(input)
                    || (input.device, input.inode)
                        == (assembly.package.device, assembly.package.inode)
            })
            || (assembly.skills.is_none()
                && record
                    .targets
                    .iter()
                    .any(|target| target.kind == TargetKind::Skill))
        {
            return Err(JournalError::Invalid("invalid assembly authority"));
        }
    }
    if before.is_some_and(|digest| !valid_digest(digest))
        || !valid_digest(after)
        || record.lock_changed != (before != Some(after))
        || (!record.lock_changed && record.phase == Phase::CommittingLock)
    {
        return Err(JournalError::Invalid("inconsistent lock digests or phase"));
    }
    let mut lives: Vec<&str> = Vec::new();
    let mut backups = HashSet::new();
    for target in &record.targets {
        let namespace_valid = match target.kind {
            TargetKind::Receipt => receipt_live_path(&target.live_path),
            _ => !target.live_path.split('/').any(|part| part == RECEIPTS),
        };
        if !namespace_valid
            || !safe_path(&target.live_path)
            || !safe_path(&target.backup_path)
            || target.live_path.split('/').any(|part| {
                part.starts_with(".noko-")
                    || part == JOURNAL_NAME
                    || part.starts_with(".pkg-txn.json.tmp-")
                    || part == ".packages.lock"
                    || part == "noko-lock.json"
            })
            || !authorized_live_paths.contains(&target.live_path)
            || target
                .before_digest
                .as_deref()
                .is_some_and(|v| !valid_digest(v))
            || target
                .after_digest
                .as_deref()
                .is_some_and(|v| !valid_digest(v))
            || (target.before_digest.is_none() && target.after_digest.is_none())
        {
            return Err(JournalError::Invalid("invalid or unauthorized target"));
        }
        let path = Path::new(&target.live_path);
        let parent = path
            .parent()
            .ok_or(JournalError::Invalid("target parent"))?;
        let name = path
            .file_name()
            .ok_or(JournalError::Invalid("target name"))?;
        let prefix = match target.kind {
            TargetKind::Package => "pkg",
            TargetKind::Skill => "skill",
            TargetKind::Receipt => "receipt",
        };
        let expected = parent
            .join(format!(".noko-{prefix}-backup-{}", record.transaction_id))
            .join(name);
        if expected != Path::new(&target.backup_path)
            || !backups.insert(target.backup_path.as_str())
        {
            return Err(JournalError::Invalid("invalid or duplicate backup"));
        }
        if lives
            .iter()
            .any(|other| Path::new(other).starts_with(path) || path.starts_with(other))
        {
            return Err(JournalError::Invalid("overlapping targets"));
        }
        lives.push(&target.live_path);
    }
    if record.targets.is_empty() {
        return Err(JournalError::Invalid("empty targets"));
    }
    Ok(())
}

pub(crate) fn encode(
    record: &Record,
    authorized: &HashSet<String>,
) -> Result<Vec<u8>, JournalError> {
    validate(record, authorized)?;
    let bytes = serde_json::to_vec(record)?;
    Ok(serde_json::to_vec(&Envelope {
        schema_version: 1,
        digest: digest(&bytes),
        record: record.clone(),
    })?)
}

pub(crate) fn decode(bytes: &[u8], authorized: &HashSet<String>) -> Result<Record, JournalError> {
    let record = decode_envelope(bytes)?;
    validate(&record, authorized)?;
    Ok(record)
}

/// Decode typed claims for read-only observation. The returned names do not authorize writes.
pub(crate) fn inspect(bytes: &[u8]) -> Result<(Record, HashSet<String>), JournalError> {
    let record = decode_envelope(bytes)?;
    let claimed = record
        .targets
        .iter()
        .map(|target| target.live_path.clone())
        .collect();
    validate(&record, &claimed)?;
    Ok((record, claimed))
}

fn decode_envelope(bytes: &[u8]) -> Result<Record, JournalError> {
    let envelope: Envelope = serde_json::from_slice(bytes)?;
    if envelope.schema_version != 1
        || !valid_digest(&envelope.digest)
        || envelope.digest != digest(&serde_json::to_vec(&envelope.record)?)
    {
        return Err(JournalError::Invalid("schema or record digest"));
    }
    if serde_json::to_vec(&envelope)? != bytes {
        return Err(JournalError::Invalid("noncanonical envelope"));
    }
    Ok(envelope.record)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    pub(crate) fn fixture() -> (Record, HashSet<String>) {
        let id = "00000000-0000-4000-8000-000000000001";
        let a = format!("sha256:{}", "a".repeat(64));
        let b = format!("sha256:{}", "b".repeat(64));
        let target = Target {
            kind: TargetKind::Package,
            live_path: "packages/foo".into(),
            backup_path: format!("packages/.noko-pkg-backup-{id}/foo"),
            before_digest: Some(a.clone()),
            after_digest: Some(b.clone()),
        };
        (
            Record {
                transaction_id: id.into(),
                phase: Phase::ApplyingTrees,
                db_sync_intent: None,
                lock_changed: true,
                before_lock_digest: Some(a),
                after_lock_digest: b,
                lock_authority: None,
                flat_authority: None,
                assembly: None,
                target_retirement: None,
                targets: vec![target],
            },
            HashSet::from(["packages/foo".into()]),
        )
    }
    #[test]
    fn sha256_known_vector() {
        assert_eq!(
            digest(b"abc"),
            "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }
    #[test]
    fn canonical_round_trip_and_tampering() {
        let (record, authorized) = fixture();
        let bytes = encode(&record, &authorized).unwrap();
        assert_eq!(decode(&bytes, &authorized).unwrap(), record);
        let mut bad = bytes.clone();
        bad.push(b' ');
        assert!(decode(&bad, &authorized).is_err());
        let mut bad = bytes;
        let pos = bad.iter().position(|b| *b == b'a').unwrap();
        bad[pos] = b'b';
        assert!(decode(&bad, &authorized).is_err());
    }
    #[test]
    fn flat_directory_authority_is_checksummed_and_has_one_parent_per_target() {
        let (mut record, authorized) = fixture();
        record.lock_authority = Some(LockAuthority {
            root: "/locks".into(),
            selector: LockSelector::Canonical,
            legacy_source_digest: None,
        });
        let parent = |path: &str| DirectoryBinding {
            path: path.into(),
            device: 1,
            inode: 2,
        };
        record.flat_authority = Some(FlatAuthority {
            scope: parent("/store"),
            lock: parent("/locks"),
            persistent_lock: FlockBinding {
                device: 1,
                inode: 3,
            },
            target_parents: vec![parent("/store/packages")],
            preparation: None,
        });
        let encoded = encode(&record, &authorized).unwrap();
        assert_eq!(decode(&encoded, &authorized).unwrap(), record);
        let text = String::from_utf8(encoded).unwrap();
        assert!(!text.contains("\"preparation\""));
        let rebound = text.replace("/store/packages", "/other/packages");
        assert!(decode(rebound.as_bytes(), &authorized).is_err());

        let mut short = record.clone();
        short
            .flat_authority
            .as_mut()
            .unwrap()
            .target_parents
            .clear();
        assert!(encode(&short, &authorized).is_err());
        let mut wrong_lock = record.clone();
        wrong_lock.flat_authority.as_mut().unwrap().lock.path = "/other".into();
        assert!(encode(&wrong_lock, &authorized).is_err());
        let mut preparing = record.clone();
        let file = |inode| ArtifactBinding { device: 1, inode };
        preparing.flat_authority.as_mut().unwrap().preparation = Some(PreparationAuthority {
            stages: vec![Some(file(4))],
            staged_lock: file(5),
            backup_lock: Some(file(6)),
        });
        assert!(encode(&preparing, &authorized).is_err());
        preparing.phase = Phase::Preparing;
        let encoded = encode(&preparing, &authorized).unwrap();
        assert_eq!(decode(&encoded, &authorized).unwrap(), preparing);
        let substituted = String::from_utf8(encoded)
            .unwrap()
            .replace("\"inode\":4", "\"inode\":7");
        assert!(decode(substituted.as_bytes(), &authorized).is_err());
        record.flat_authority.as_mut().unwrap().scope.path = "/store/../other".into();
        assert!(encode(&record, &authorized).is_err());
    }

    #[test]
    fn lock_authority_is_optional_and_strictly_bound() {
        let (mut record, authorized) = fixture();
        let old = encode(&record, &authorized).unwrap();
        assert!(!std::str::from_utf8(&old).unwrap().contains("lockAuthority"));
        assert_eq!(decode(&old, &authorized).unwrap(), record);

        record.lock_authority = Some(LockAuthority {
            root: "/project".into(),
            selector: LockSelector::Canonical,
            legacy_source_digest: None,
        });
        let bytes = encode(&record, &authorized).unwrap();
        assert_eq!(decode(&bytes, &authorized).unwrap(), record);
        for invalid in [
            "",
            "project",
            "/project/",
            "/project/../other",
            "/project//other",
        ] {
            record.lock_authority.as_mut().unwrap().root = invalid.into();
            assert!(encode(&record, &authorized).is_err(), "{invalid}");
        }
        let authority = record.lock_authority.as_mut().unwrap();
        authority.root = "/".into();
        authority.selector = LockSelector::Legacy;
        assert!(encode(&record, &authorized).is_err());
        record.lock_changed = false;
        record.after_lock_digest = record.before_lock_digest.clone().unwrap();
        assert!(encode(&record, &authorized).is_ok());
    }
    #[test]
    fn absent_before_lock_has_a_required_canonical_null() {
        let (mut record, authorized) = fixture();
        record.before_lock_digest = None;
        let bytes = encode(&record, &authorized).unwrap();
        assert_eq!(decode(&bytes, &authorized).unwrap(), record);
        let canonical = std::str::from_utf8(&bytes).unwrap();
        assert!(canonical.contains(r#""beforeLockDigest":null"#));
        let omitted = canonical.replace(r#""beforeLockDigest":null,"#, "");
        assert_ne!(canonical, omitted);
        assert!(matches!(
            decode(omitted.as_bytes(), &authorized),
            Err(JournalError::Invalid("noncanonical envelope"))
        ));
        record.lock_changed = false;
        assert!(encode(&record, &authorized).is_err());

        record.lock_changed = true;
        record.before_lock_digest = Some(digest(b""));
        let present = encode(&record, &authorized).unwrap();
        assert_ne!(present, bytes);
        assert_eq!(decode(&present, &authorized).unwrap(), record);
        record.before_lock_digest = Some(String::new());
        assert!(encode(&record, &authorized).is_err());
    }

    #[test]
    fn rejects_reserved_live_paths_even_if_authorized() {
        let (mut record, _) = fixture();
        record.targets[0].live_path = "packages/.noko-pkg-stage-x/foo".into();
        let authorized = HashSet::from([record.targets[0].live_path.clone()]);
        assert!(validate(&record, &authorized).is_err());
    }
    fn add_target(record: &mut Record, kind: TargetKind, live: &str, prefix: &str) {
        let path = Path::new(live);
        let parent = path.parent().unwrap();
        let backup = parent
            .join(format!(".noko-{prefix}-backup-{}", record.transaction_id))
            .join(path.file_name().unwrap());
        record.targets.push(Target {
            kind,
            live_path: live.into(),
            backup_path: backup.to_str().unwrap().into(),
            before_digest: None,
            after_digest: Some(digest(b"receipt fixture")),
        });
    }

    #[test]
    fn receipts_require_exact_independent_authorization_and_round_trip() {
        for key in ["foo", "%40fixture%2Ffoo"] {
            let (mut record, mut allowed) = fixture();
            let live = format!("packages/.pkg-admissions/{key}.json");
            add_target(&mut record, TargetKind::Receipt, &live, "receipt");
            assert!(encode(&record, &allowed).is_err());
            assert!(allowed.insert(live));
            let bytes = encode(&record, &allowed).unwrap();
            assert_eq!(decode(&bytes, &allowed).unwrap(), record);

            let receipt = record.targets.last_mut().unwrap();
            receipt.backup_path = receipt
                .backup_path
                .replace("-receipt-backup-", "-pkg-backup-");
            assert!(encode(&record, &allowed).is_err());
        }
    }

    #[test]
    fn receipt_paths_reject_noncanonical_keys_and_namespace_crossing() {
        for invalid in [
            "packages/.pkg-admissions",
            "packages/.pkg-admissions/.json",
            "packages/.pkg-admissions/nested/foo.json",
            "packages/.pkg-admissions/foo",
            "packages/.pkg-admissions/%40fixture%2ffoo.json",
            "packages/.pkg-admissions/%40%2Ffoo.json",
            "packages/.pkg-admissions/%40fixture%2F.json",
            "packages/.pkg-admissions/Foo.json",
            "elsewhere/.pkg-admissions/foo.json",
            "packages/foo.json",
        ] {
            let (mut record, mut allowed) = fixture();
            allowed.insert(invalid.into());
            add_target(&mut record, TargetKind::Receipt, invalid, "receipt");
            assert!(encode(&record, &allowed).is_err(), "{invalid}");
        }

        for (kind, prefix) in [(TargetKind::Package, "pkg"), (TargetKind::Skill, "skill")] {
            let (mut record, mut allowed) = fixture();
            let live = "packages/.pkg-admissions/foo.json";
            allowed.insert(live.into());
            add_target(&mut record, kind, live, prefix);
            assert!(encode(&record, &allowed).is_err());
        }
    }

    #[test]
    fn rejects_unauthorized_duplicate_and_bad_locks() {
        let (mut record, authorized) = fixture();
        assert!(validate(&record, &HashSet::new()).is_err());
        record.targets.push(record.targets[0].clone());
        assert!(validate(&record, &authorized).is_err());
        record.targets.pop();
        record.lock_changed = false;
        assert!(validate(&record, &authorized).is_err());
    }
}
