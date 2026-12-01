//! Durable pre-attachment evidence, scoped to one reservation and stage.
use super::*;
use crate::mount_stage::{StageEvidence, StageObjectEvidence};

#[derive(Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct ObjectIdentity {
    dev: u64,
    ino: u64,
}

impl From<Identity> for ObjectIdentity {
    fn from(value: Identity) -> Self {
        Self {
            dev: value.dev,
            ino: value.ino,
        }
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct ObjectEvidence {
    identity: ObjectIdentity,
    unique_mount_id: u64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct StageRecord {
    version: u8,
    attempt: String,
    stage: String,
    boot_id: String,
    mount_namespace: ObjectIdentity,
    root_unique_mount_id: u64,
    placeholder: ObjectEvidence,
    detached: ObjectEvidence,
}

pub(super) struct Binding {
    pub key: (String, String),
    pub source: (u64, u64),
    pub placeholder_dev: u64,
    pub detached_mount: (String, u64),
}

impl StageRecord {
    pub(super) fn into_evidence(self) -> StageEvidence {
        let identity = |value: ObjectIdentity| Identity {
            dev: value.dev,
            ino: value.ino,
        };
        let object = |value: ObjectEvidence| StageObjectEvidence {
            identity: identity(value.identity),
            unique_mount_id: value.unique_mount_id,
        };
        StageEvidence {
            boot_id: self.boot_id,
            mount_namespace: identity(self.mount_namespace),
            root_unique_mount_id: self.root_unique_mount_id,
            placeholder: object(self.placeholder),
            detached: object(self.detached),
        }
    }

    pub(super) fn binding(self) -> Binding {
        Binding {
            key: (self.attempt, self.stage),
            source: (self.detached.identity.dev, self.detached.identity.ino),
            placeholder_dev: self.placeholder.identity.dev,
            detached_mount: (self.boot_id, self.detached.unique_mount_id),
        }
    }
}

pub(super) fn parse_name(name: &str) -> Option<(&str, &str)> {
    let (attempt, stage) = name.strip_prefix("stage-")?.split_once("--")?;
    (valid_name(attempt) && valid_name(stage)).then_some((attempt, stage))
}

fn valid_boot_id(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(index, byte)| {
            if matches!(index, 8 | 13 | 18 | 23) {
                byte == b'-'
            } else {
                byte.is_ascii_hexdigit()
            }
        })
}

pub(super) fn publish(
    journal: &Journal,
    attempt: &str,
    stage: &str,
    evidence: &StageEvidence,
) -> io::Result<()> {
    let record = StageRecord {
        version: 1,
        attempt: attempt.to_owned(),
        stage: stage.to_owned(),
        boot_id: evidence.boot_id.clone(),
        mount_namespace: evidence.mount_namespace.into(),
        root_unique_mount_id: evidence.root_unique_mount_id,
        placeholder: ObjectEvidence {
            identity: evidence.placeholder.identity.into(),
            unique_mount_id: evidence.placeholder.unique_mount_id,
        },
        detached: ObjectEvidence {
            identity: evidence.detached.identity.into(),
            unique_mount_id: evidence.detached.unique_mount_id,
        },
    };
    let name = format!("stage-{attempt}--{stage}");
    let mut bytes = serde_json::to_vec(&record).map_err(io::Error::other)?;
    bytes.push(b'\n');
    journal.publish_record(&name, &bytes)?;
    Ok(())
}

pub(super) fn read(journal: &Journal, name: &str) -> io::Result<StageRecord> {
    let (attempt, stage) = parse_name(name).ok_or_else(denied)?;
    let bytes = read_record(journal.open_record(name)?)?;
    let record: StageRecord = serde_json::from_slice(&bytes).map_err(|_| denied())?;
    if record.version != 1
        || record.attempt != attempt
        || record.stage != stage
        || !valid_boot_id(&record.boot_id)
        || record.placeholder.unique_mount_id != record.root_unique_mount_id
        || record.detached.unique_mount_id == record.root_unique_mount_id
    {
        return Err(denied());
    }
    Ok(record)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, os::unix::fs::PermissionsExt};

    fn record(attempt: &str, stage: &str) -> StageRecord {
        StageRecord {
            version: 1,
            attempt: attempt.into(),
            stage: stage.into(),
            boot_id: "12345678-1234-1234-1234-123456789abc".into(),
            mount_namespace: ObjectIdentity { dev: 1, ino: 2 },
            root_unique_mount_id: 10,
            placeholder: ObjectEvidence {
                identity: ObjectIdentity { dev: 1, ino: 7 },
                unique_mount_id: 10,
            },
            detached: ObjectEvidence {
                identity: ObjectIdentity { dev: 4, ino: 5 },
                unique_mount_id: 11,
            },
        }
    }

    fn save(journal: &Journal, attempt: &str, stage: &str, record: &StageRecord) -> io::Result<()> {
        journal.publish_record(
            &format!("stage-{attempt}--{stage}"),
            &serde_json::to_vec(record).unwrap(),
        )?;
        Ok(())
    }

    #[test]
    fn exact_marker_is_admitted_and_bound_to_reserved_source() {
        let dir = tempfile::tempdir().unwrap();
        let custody = super::super::tests::fixture(dir.path(), 2);
        let lease = super::super::tests::record();
        super::super::tests::save(dir.path(), &lease);
        let stage = &lease.slots[0].stage;
        save(
            &custody.journal,
            &lease.attempt,
            stage,
            &record(&lease.attempt, stage),
        )
        .unwrap();
        assert!(custody.journal.validate_records().is_ok());
        assert!(
            save(
                &custody.journal,
                &lease.attempt,
                stage,
                &record(&lease.attempt, stage)
            )
            .is_err()
        );
        assert!(custody.journal.verify_no_pending(&lease.attempt).is_err());
    }

    #[test]
    fn foreign_scope_and_corrupt_evidence_are_denied() {
        for variant in 0..5 {
            let dir = tempfile::tempdir().unwrap();
            let custody = super::super::tests::fixture(dir.path(), 2);
            let lease = super::super::tests::record();
            super::super::tests::save(dir.path(), &lease);
            let attempt = if variant == 1 {
                super::super::tests::record().attempt
            } else {
                lease.attempt.clone()
            };
            let stage = if variant == 2 {
                super::super::tests::record().slots[0].stage.clone()
            } else {
                lease.slots[0].stage.clone()
            };
            let mut e = record(&attempt, &stage);
            if variant == 0 {
                e.detached.identity.ino += 1;
            }
            save(&custody.journal, &attempt, &stage, &e).unwrap();
            let path = dir.path().join(format!("stage-{attempt}--{stage}"));
            if variant >= 3 {
                let mut value: serde_json::Value =
                    serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
                if variant == 3 {
                    value["version"] = 2.into();
                } else {
                    value["stage"] = "misbound".into();
                }
                fs::write(&path, serde_json::to_vec(&value).unwrap()).unwrap();
            }
            assert!(
                custody.journal.validate_records().is_err(),
                "variant {variant}"
            );
        }
    }

    #[test]
    fn pending_torn_stage_blocks_only_its_exact_attempt() {
        let dir = tempfile::tempdir().unwrap();
        let custody = super::super::tests::fixture(dir.path(), 3);
        let lease = super::super::tests::record();
        let other = super::super::tests::record();
        super::super::tests::save(dir.path(), &lease);
        super::super::tests::save(dir.path(), &other);
        let path = dir.path().join(format!(
            "pending-stage-{}--{}",
            lease.attempt, lease.slots[0].stage
        ));
        fs::write(&path, b"torn").unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
        assert!(custody.journal.validate_records().is_ok());
        assert!(custody.journal.verify_no_pending(&lease.attempt).is_err());
        assert!(custody.journal.verify_no_pending(&other.attempt).is_ok());
    }
    #[test]
    fn duplicate_mount_and_wrong_placeholder_are_denied() {
        for duplicate in [false, true] {
            let dir = tempfile::tempdir().unwrap();
            let custody = super::super::tests::fixture(dir.path(), 3);
            let first = super::super::tests::record();
            let second = super::super::tests::record();
            super::super::tests::save(dir.path(), &first);
            super::super::tests::save(dir.path(), &second);
            let first_stage = &first.slots[0].stage;
            let mut first_record = record(&first.attempt, first_stage);
            if !duplicate {
                first_record.placeholder.identity.dev += 1;
            }
            save(&custody.journal, &first.attempt, first_stage, &first_record).unwrap();
            if duplicate {
                let second_stage = &second.slots[0].stage;
                save(
                    &custody.journal,
                    &second.attempt,
                    second_stage,
                    &record(&second.attempt, second_stage),
                )
                .unwrap();
            }
            assert!(custody.journal.validate_records().is_err());
        }
    }

    #[test]
    fn malformed_pending_stage_is_not_ignored_by_its_attempt() {
        let dir = tempfile::tempdir().unwrap();
        let custody = super::super::tests::fixture(dir.path(), 3);
        let lease = super::super::tests::record();
        let other = super::super::tests::record();
        let path = dir
            .path()
            .join(format!("pending-stage-{}--torn", lease.attempt));
        fs::write(&path, b"torn").unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
        assert!(custody.journal.verify_no_pending(&lease.attempt).is_err());
        assert!(custody.journal.verify_no_pending(&other.attempt).is_ok());
        assert!(custody.journal.validate_records().is_err());
    }
}
