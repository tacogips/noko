use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use chrono::{DateTime, Duration, Utc};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "terminal",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "planTerminalRetention",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "capEligible",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "planTerminalRetention",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "canAcquireSessionLock",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-retention",
            item: "noko_retention::exec_lock::SessionExecutionLockRegistry::acquire",
            why: "noko_retention::exec_lock::SessionExecutionLockRegistry::acquire: Lock acquisition and retirement checks combine file locks, filesystem identity and SQLite reads; a pure modeled decision requires separating these effects.",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "canWriteMessageRow",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-retention",
            item: "noko_retention::triggers::{ensure_session_retention_triggers,install}",
            why: "noko_retention::triggers::{ensure_session_retention_triggers,install}: Message tombstone admission is generated as SQLite trigger SQL and evaluated against database rows; a pure predicate requires separating SQL row access from the decision.",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "canResumeCleanup",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-retention",
            item: "noko_retention::executor::resume_pending",
            why: "noko_retention::executor::resume_pending: Cleanup reads persisted tombstones, acquires file locks and invokes cleanup before updating SQLite; a pure admission decision requires separating those effects.",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "logEligible",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "planLogRetention",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "shouldUnlinkLog",
        kind: AdapterKind::Relational {
            call: unlink_log,
            relation: same_plan,
            why: "Synthetic identities preserve selected-field differences on a real file; a missing current entry maps only a NotFound error to false.",
        },
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "sampleLog",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "planLogRetention",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "sampleTombstone",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "planTerminalRetention",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "ageEligible",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "planTerminalRetention",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "sumBytes",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "planTerminalRetention",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "sampleFamily",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "planTerminalRetention",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "classifyFamilyProtection",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "planTerminalRetention",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "checkFamilyAdmission",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-retention",
            item: "noko_retention::executor_family::execute_family_mode",
            why: "noko_retention::executor_family::execute_family_mode: Admission replans selected members using transaction-bound SQLite reads and locks; a modeled predicate requires separating those reads and state mutations.",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "choose",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "planTerminalRetention",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "planTerminalRetention",
        kind: AdapterKind::Relational {
            call: plan_families,
            relation: same_plan,
            why: "Unique singleton root families and a sufficient work limit share the metadata planner's domain; the memory planner is cross-checked when all families are age-expired.",
        },
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "chooseLogs",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "planLogRetention",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "planLogRetention",
        kind: AdapterKind::Relational {
            call: plan_logs,
            relation: same_plan,
            why: "Filesystem entries match their modeled kind and visibility; the work limit admits every entry and Rust returns candidates instead of model entries.",
        },
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "rowSessionRefs",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-retention",
            item: "noko_retention::triggers::ensure_session_retention_triggers",
            why: "noko_retention::triggers::ensure_session_retention_triggers: Reference checks are built from schema-dependent SQLite trigger expressions over NEW rows; a model-level pure function requires extracting those expressions from SQL and schema introspection.",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "canWriteSessionRow",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-retention",
            item: "noko_retention::triggers::{ensure_session_retention_triggers,install}",
            why: "noko_retention::triggers::{ensure_session_retention_triggers,install}: Session tombstone admission is generated as SQLite trigger SQL and evaluated against database rows; a pure predicate requires separating SQL row access from the decision.",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "planTombstoneResume",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-retention",
            item: "noko_retention::executor::resume_pending",
            why: "noko_retention::executor::resume_pending: Cleanup selection reads SQLite tombstones and interleaves locks, cleanup and database updates; a standalone model plan requires separating those effects.",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "descendantsOlderThanCutoff",
        kind: AdapterKind::Relational {
            call: older,
            relation: same_plan,
            why: "Tree timestamps and cutoff are nanoseconds since the Unix epoch; directory timestamps are set below positive cutoffs.",
        },
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "containsUnreadable",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "descendantsOlderThanCutoff",
        }),
    },
    AdapterEntry {
        module: "Runtime.RetentionPolicy",
        function: "logGraceInterval",
        kind: AdapterKind::Direct {
            call: grace_interval,
        },
    },
];

fn number(value: &Value) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(value).map_err(|e| AdapterError::Decode(e.to_string()))
}

fn field<'a>(v: &'a Value, key: &str) -> Result<&'a Value, AdapterError> {
    v.get(key).ok_or_else(|| AdapterError::Decode(key.into()))
}

fn plan_logs(args: &Value) -> Result<Value, AdapterError> {
    let p = field(args, "p")?;
    let now = number(field(args, "now")?)?;
    let now_i = i64::try_from(now).map_err(|_| AdapterError::Domain("timestamp".into()))?;
    let now_dt = DateTime::<Utc>::from_timestamp(now_i, 0)
        .ok_or_else(|| AdapterError::Domain("timestamp".into()))?;
    let age = number(field(p, "maxAge")?)?;
    let max_bytes = if field(p, "maxBytes")?.is_null() {
        u64::MAX
    } else {
        number(field(p, "maxBytes")?)?
    };
    let limit = number(field(p, "familyLimit")?)?;
    let entries = field(args, "entries")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("entries".into()))?;
    if limit < entries.len() as u64 {
        return Err(AdapterError::Domain("work limit".into()));
    }
    let mut rust_entries = Vec::new();
    for e in entries {
        let name = field(e, "name")?
            .as_str()
            .ok_or_else(|| AdapterError::Decode("name".into()))?;
        let hidden = field(e, "hidden")?
            .as_bool()
            .ok_or_else(|| AdapterError::Decode("hidden".into()))?;
        if hidden != name.starts_with('.') {
            return Err(AdapterError::Domain("name visibility".into()));
        }
        let kind = field(field(e, "kind")?, "kind")?
            .as_str()
            .ok_or_else(|| AdapterError::Decode("kind".into()))?;
        if !matches!(kind, "regular" | "directory") {
            return Err(AdapterError::Domain("fixture kind".into()));
        }
        if hidden || kind != "regular" {
            continue;
        }
        let modified = number(field(e, "modifiedAt")?)?;

        let modified_i =
            i64::try_from(modified).map_err(|_| AdapterError::Domain("timestamp".into()))?;
        let modified_at = DateTime::<Utc>::from_timestamp(modified_i, 0)
            .ok_or_else(|| AdapterError::Domain("timestamp".into()))?;
        rust_entries.push(noko_memory::retention::LogEntry {
            path: field(e, "name")?
                .as_str()
                .ok_or_else(|| AdapterError::Decode("name".into()))?
                .into(),
            kind: noko_memory::retention::EntryKind::File,
            device: number(field(e, "device")?)?,
            inode: number(field(e, "inode")?)?,
            bytes: number(field(e, "size")?)?,
            modified_at,
        });
    }
    let age = i64::try_from(age)
        .ok()
        .and_then(Duration::try_seconds)
        .ok_or_else(|| AdapterError::Domain("age".into()))?;
    let plan = noko_memory::retention::plan_log_retention(
        &rust_entries,
        &noko_memory::retention::RetentionConfig {
            max_age: age,
            max_bytes,
        },
        now_dt,
    );
    let temp = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let dir = temp.path();
    let result = (|| {
        let mut observations = Vec::new();
        for e in entries {
            let name = field(e, "name")?
                .as_str()
                .ok_or_else(|| AdapterError::Decode("name".into()))?;
            if name.is_empty() || name == "." || name == ".." || name.contains('/') {
                return Err(AdapterError::Domain("file name".into()));
            }
            let size = number(field(e, "size")?)?;
            if size > 4096 {
                return Err(AdapterError::Domain("fixture size".into()));
            }
            let path = dir.join(name);
            let file = if field(field(e, "kind")?, "kind")?.as_str() == Some("directory") {
                std::fs::create_dir(&path).map_err(|e| AdapterError::Rust(e.to_string()))?;
                std::fs::File::open(&path).map_err(|e| AdapterError::Rust(e.to_string()))?
            } else {
                let file = std::fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(&path)
                    .map_err(|e| AdapterError::Rust(e.to_string()))?;
                file.set_len(size)
                    .map_err(|e| AdapterError::Rust(e.to_string()))?;
                file
            };
            let modified = number(field(e, "modifiedAt")?)?;
            file.set_times(
                std::fs::FileTimes::new()
                    .set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(modified)),
            )
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        }
        let root_path = dir
            .canonicalize()
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        let root = noko_fsafe::Root::open(&root_path, false, None)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        for e in entries {
            let name = field(e, "name")?
                .as_str()
                .ok_or_else(|| AdapterError::Decode("name".into()))?;
            observations.push(noko_retention::logplan::LogEntry {
                name: name.to_owned(),
                stat: root
                    .stat_at(name)
                    .map_err(|e| AdapterError::Rust(e.to_string()))?,
            });
        }
        let policy = noko_retention::logplan::LogPolicy {
            max_age_seconds: Some(age.num_seconds() as u64),
            max_bytes: if max_bytes == u64::MAX {
                None
            } else {
                Some(max_bytes)
            },
            removal_limit: limit as usize,
        };
        let filesystem_plan = noko_retention::logplan::plan_logs(observations, policy, now_i)
            .ok_or_else(|| AdapterError::Domain("log policy".into()))?;
        let selected: Vec<_> = filesystem_plan
            .selected
            .iter()
            .map(|candidate| {
                entries
                    .iter()
                    .find(|e| {
                        e.get("name").and_then(Value::as_str) == Some(candidate.name.as_str())
                    })
                    .cloned()
                    .ok_or_else(|| AdapterError::Domain("entry".into()))
            })
            .collect::<Result<_, _>>()?;
        if rust_entries.iter().all(|e| {
            e.modified_at + Duration::seconds(noko_retention::logplan::LOG_GRACE_INTERVAL) <= now_dt
        }) {
            let memory_names: Vec<_> = plan
                .candidates
                .iter()
                .map(|c| c.entry.path.to_string_lossy().into_owned())
                .collect();
            let filesystem_names: Vec<_> = filesystem_plan
                .selected
                .iter()
                .map(|c| c.name.clone())
                .collect();
            if memory_names != filesystem_names {
                return Err(AdapterError::Rust("log planners disagree".into()));
            }
        }
        Ok(json!(selected))
    })();
    temp.close()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    result
}

fn same_plan(_args: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}

fn plan_families(args: &Value) -> Result<Value, AdapterError> {
    use noko_retention::family::{ByteKind, FamilyPolicy, Scope, SessionMetadata, SessionStatus};
    let p = field(args, "p")?;
    let now = number(field(args, "now")?)?;
    let age = number(field(p, "maxAge")?)?;
    let max_bytes = if field(p, "maxBytes")?.is_null() {
        None
    } else {
        Some(number(field(p, "maxBytes")?)?)
    };
    let limit = number(field(p, "familyLimit")?)? as usize;
    let fs = field(args, "fs")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("fs".into()))?;
    if limit < fs.len() || age == 0 || max_bytes == Some(0) {
        return Err(AdapterError::Domain("policy".into()));
    }
    let now_i = i64::try_from(now).map_err(|_| AdapterError::Domain("now".into()))?;
    let date = DateTime::<Utc>::from_timestamp(now_i, 0)
        .ok_or_else(|| AdapterError::Domain("now".into()))?;
    let mut sessions = Vec::new();
    let mut memory = Vec::new();
    let mut pins = std::collections::BTreeSet::new();
    let mut kept = std::collections::BTreeSet::new();
    let mut scoped = std::collections::BTreeSet::new();
    let mut has_out_of_scope = false;
    let mut all_expired = true;
    for f in fs {
        let id = field(f, "rootId")?
            .as_str()
            .ok_or_else(|| AdapterError::Decode("rootId".into()))?;
        let members = field(f, "memberIds")?
            .as_array()
            .ok_or_else(|| AdapterError::Decode("memberIds".into()))?;
        let statuses = field(f, "memberStatuses")?
            .as_array()
            .ok_or_else(|| AdapterError::Decode("statuses".into()))?;
        if members.is_empty() || members.len() != statuses.len() || members[0].as_str() != Some(id)
        {
            return Err(AdapterError::Domain("members and statuses".into()));
        }
        let flag = |key| {
            field(f, key)?
                .as_bool()
                .ok_or_else(|| AdapterError::Decode(key.into()))
        };
        let in_kept = flag("inKeptWorkflow")?;
        let lineage_valid = flag("lineageValid")?;
        let in_scope = flag("rootInScope")?;
        if in_kept {
            kept.insert(id.to_owned());
        }
        if in_scope {
            scoped.insert(id.to_owned());
        } else {
            has_out_of_scope = true;
        }
        let statuses: Vec<_> = statuses
            .iter()
            .map(|value| match field(value, "kind")?.as_str() {
                Some("completed") => Ok(SessionStatus::Completed),
                Some("failed") => Ok(SessionStatus::Failed),
                Some("cancelled") => Ok(SessionStatus::Cancelled),
                Some("created") => Ok(SessionStatus::Created),
                Some("running") => Ok(SessionStatus::Running),
                Some("suspended") => Ok(SessionStatus::Suspended),
                _ => Err(AdapterError::Domain("status".into())),
            })
            .collect::<Result<_, _>>()?;
        let updated = number(field(f, "updatedAt")?)?;
        all_expired &= updated.checked_add(age).is_some_and(|x| x <= now);
        let updated_i =
            i64::try_from(updated).map_err(|_| AdapterError::Domain("updated".into()))?;
        let bytes = number(field(f, "bytes")?)?;
        let boolean = |key| {
            field(f, key)?
                .as_bool()
                .ok_or_else(|| AdapterError::Decode(key.into()))
        };
        let lease = boolean("hasActiveLease")?;
        let task = boolean("hasActiveTask")?;
        let handover = boolean("hasPendingHandover")?;
        let pinned = boolean("isPinned")?;
        if pinned {
            pins.insert(id.to_owned());
        }
        for (index, (member, status)) in members.iter().zip(&statuses).enumerate() {
            let member = member
                .as_str()
                .ok_or_else(|| AdapterError::Decode("memberId".into()))?;
            let parent = if index == 0 {
                (!lineage_valid).then(|| format!("missing-parent-{id}"))
            } else {
                Some(id.to_owned())
            };
            sessions.push(SessionMetadata {
                session_id: member.into(),
                workflow_id: id.into(),
                root_id: id.into(),
                parent_id: parent,
                statuses: vec![*status],
                updated_at: Some(updated_i),
                result_bytes: if index == 0 { bytes } else { 0 },
                message_bytes: 0,
                active_lease: lease && index == 0,
                active_task: task && index == 0,
                pending_handover: handover && index == 0,
                pins: if pinned && index == 0 {
                    vec!["pin".into()]
                } else {
                    vec![]
                },
            });
        }
        let entry = noko_memory::retention::LogEntry {
            path: id.into(),
            kind: noko_memory::retention::EntryKind::File,
            device: 0,
            inode: 0,
            bytes,
            modified_at: date,
        };
        memory.push(noko_memory::retention::SessionFamily {
            id: id.into(),
            terminal: statuses.iter().all(|status| {
                matches!(
                    status,
                    SessionStatus::Completed | SessionStatus::Failed | SessionStatus::Cancelled
                )
            }),
            active: lease || task || handover,
            externally_referenced: in_kept || !lineage_valid || !in_scope,
            entries: vec![entry],
        });
    }
    if has_out_of_scope && !kept.is_empty() {
        return Err(AdapterError::Domain("mixed scope modes".into()));
    }
    let policy = FamilyPolicy {
        max_age_seconds: Some(age),
        max_bytes,
        family_limit: limit,
        scope: if has_out_of_scope {
            Scope::Explicit(scoped)
        } else {
            Scope::AllExcept(kept)
        },
        byte_kind: ByteKind::Results,
    };
    let plan = noko_retention::family::plan_families(sessions, &policy, now_i)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    if all_expired {
        let mem_plan = noko_memory::retention::plan_terminal_families(&memory, &pins, date);
        let mem_ids: std::collections::BTreeSet<_> = mem_plan
            .candidates
            .iter()
            .map(|x| x.entry.path.to_string_lossy().into_owned())
            .collect();
        let selected_ids: std::collections::BTreeSet<_> =
            plan.selected.iter().map(|f| f.root_id.clone()).collect();
        if mem_ids != selected_ids {
            return Err(AdapterError::Rust("memory planner disagrees".into()));
        }
    }
    let selected: Vec<_> = plan
        .selected
        .iter()
        .map(|f| {
            fs.iter()
                .find(|x| x.get("rootId").and_then(Value::as_str) == Some(f.root_id.as_str()))
                .cloned()
                .ok_or_else(|| AdapterError::Domain("root".into()))
        })
        .collect::<Result<_, _>>()?;
    Ok(
        json!({"selected":selected,"beforeBytes":plan.before_bytes.to_string(),"projectedRemainingBytes":plan.remaining_bytes.to_string()}),
    )
}

#[cfg(unix)]
fn older(args: &Value) -> Result<Value, AdapterError> {
    use std::os::unix::fs::PermissionsExt;
    fn build(
        tree: &Value,
        path: &std::path::Path,
        unreadable: &mut Vec<std::path::PathBuf>,
    ) -> Result<(), AdapterError> {
        let kind = field(tree, "kind")?
            .as_str()
            .ok_or_else(|| AdapterError::Decode("kind".into()))?;
        let fields = field(tree, "fields")?;
        let ioerr = |e: std::io::Error| AdapterError::Rust(e.to_string());
        match kind {
            "file" => {
                std::fs::write(path, []).map_err(ioerr)?;
                let n = number(field(fields, "mtime")?)?;
                let file = std::fs::File::open(path).map_err(ioerr)?;
                file.set_times(
                    std::fs::FileTimes::new()
                        .set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_nanos(n)),
                )
                .map_err(ioerr)?;
            }
            "dir" => {
                std::fs::create_dir(path).map_err(ioerr)?;
                let children = field(fields, "children")?
                    .as_array()
                    .ok_or_else(|| AdapterError::Decode("children".into()))?;
                for (i, child) in children.iter().enumerate() {
                    build(child, &path.join(i.to_string()), unreadable)?;
                }
                let file = std::fs::File::open(path).map_err(ioerr)?;
                file.set_times(std::fs::FileTimes::new().set_modified(std::time::UNIX_EPOCH))
                    .map_err(ioerr)?;
            }
            "unreadable" => {
                std::fs::create_dir(path).map_err(ioerr)?;
                unreadable.push(path.to_path_buf());
                std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o000))
                    .map_err(ioerr)?;
            }
            _ => return Err(AdapterError::Decode("kind".into())),
        }
        Ok(())
    }
    let cutoff = number(field(args, "cutoff")?)?;
    if cutoff == 0 {
        return Err(AdapterError::Domain("positive cutoff".into()));
    }
    let temp = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let dir = temp.path();
    let mut unreadable = Vec::new();
    let result = (|| {
        build(field(args, "tree")?, &dir.join("tree"), &mut unreadable)?;
        let root_path = dir
            .canonicalize()
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        let root = noko_fsafe::Root::open(&root_path, false, None)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        Ok(json!(noko_retention::gc::descendants_are_older(
            &root,
            "tree",
            i128::from(cutoff)
        )))
    })();
    for path in unreadable {
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    temp.close()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    result
}

#[cfg(not(unix))]
fn older(_args: &Value) -> Result<Value, AdapterError> {
    Err(AdapterError::Domain(
        "filesystem traversal requires Unix".into(),
    ))
}

fn grace_interval(_args: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_retention::logplan::LOG_GRACE_INTERVAL.to_string()
    ))
}

fn unlink_log(args: &Value) -> Result<Value, AdapterError> {
    let selected = field(args, "selected")?;
    let current = field(args, "current")?;
    let temp = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let dir = temp.path();
    let result = (|| {
        let path = dir
            .canonicalize()
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        let root = noko_fsafe::Root::open(&path, false, None)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        std::fs::write(dir.join("log"), []).map_err(|e| AdapterError::Rust(e.to_string()))?;
        let mut stat = root
            .stat_at("log")
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        if current.is_null() {
            std::fs::remove_file(dir.join("log")).map_err(|e| AdapterError::Rust(e.to_string()))?;
        } else {
            if field(field(current, "kind")?, "kind")?.as_str() != Some("regular") {
                return Err(AdapterError::Domain("current must be regular".into()));
            }
            if number(field(selected, "device")?)? != number(field(current, "device")?)? {
                stat.info.identity.dev ^= 1;
            }
            if number(field(selected, "inode")?)? != number(field(current, "inode")?)? {
                stat.info.identity.ino ^= 1;
            }
            if number(field(selected, "size")?)? != number(field(current, "size")?)? {
                stat.info.size ^= 1;
            }
            if number(field(selected, "modifiedAt")?)? != number(field(current, "modifiedAt")?)? {
                stat.mtime_ns += 1;
            }
        }
        let entry = noko_retention::logplan::LogEntry {
            name: "log".into(),
            stat,
        };
        let outcome = noko_retention::logplan::unlink_if_unchanged(&root, &entry);
        if current.is_null() {
            match outcome {
                Err(noko_fsafe::FsafeError::Io { source, .. })
                    if source.kind() == std::io::ErrorKind::NotFound =>
                {
                    Ok(json!(false))
                }
                other => Err(AdapterError::Rust(format!(
                    "expected NotFound for absent log, got {other:?}"
                ))),
            }
        } else {
            outcome
                .map(|v| json!(v))
                .map_err(|e| AdapterError::Rust(e.to_string()))
        }
    })();
    temp.close()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    result
}
