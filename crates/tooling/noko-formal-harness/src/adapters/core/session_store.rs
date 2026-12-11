use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_session::{
    model::{FailureKind, SessionStatus},
    store::StoreError,
};
use noko_store_sqlite::policy::{
    self, FamilyDeletionInput, SchemaProbe, SnapshotMeta, TerminalWriteInput,
};
use serde_json::{Value, json};
const MODULE: &str = "Core.SessionStore";
macro_rules! direct {
    ($name:literal,$call:ident) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Direct { call: $call },
        }
    };
}
macro_rules! hook {
    ($name:literal,$item:literal,$why:literal) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Exempt(Exemption::NeedsHook {
                crate_name: "noko-store-sqlite",
                item: $item,
                why: $why,
            }),
        }
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    direct!("hasCompletePath", path),
    direct!("decideDiscard", discard),
    direct!("decideTerminalWrite", terminal_write),
    direct!("decideFamilyDeletion", family),
    direct!("SessionStatus.isTerminal", terminal),
    direct!("currentGeneration", generation),
    direct!("registeredSources", sources),
    AdapterEntry {
        module: MODULE,
        function: "canCreateFreshStore",
        kind: AdapterKind::Relational {
            call: fresh,
            relation: |_, actual, expected| actual == expected,
            why: "On layouts with absent main and uncommitted sidecars, schema::open creates a database only when no orphan sidecar exists.",
        },
    },
    hook!(
        "executeDiscard",
        "noko_store_sqlite::schema::open_with_authority",
        "noko_store_sqlite::schema::open_with_authority calls schema::discard::{present_main,orphan_sidecars}, which verifies pinned entries and unlinks the SQLite main and sidecar files. Modeling failure flags requires separating decisions from filesystem operations and injecting failures."
    ),
    AdapterEntry {
        module: MODULE,
        function: "reopenOrphanSidecars",
        kind: AdapterKind::Relational {
            call: reopen_orphans,
            relation: |_, actual, expected| actual == expected,
            why: "Without exclusive directory control, schema::open rejects orphan sidecars and leaves the files unchanged; the authority branch is not observable through the public API.",
        },
    },
    hook!(
        "releaseFuel",
        "payload::release_scope",
        "payload::release_scope: the repeated SQL DELETE loop has no fuel parameter and returns only total deletions. Exposing a bounded step requires refactoring the loop and its transactional SQL execution."
    ),
    hook!(
        "releasePayloads",
        "payload::release_scope",
        "payload::release_scope: the graph sweep performs SQL DELETEs and dependent-reference cleanup in a transaction; isolating the modeled graph transition requires separating the state transition from those database operations."
    ),
    hook!(
        "sweepStep",
        "payload::release_scope",
        "payload::release_scope: each sweep iteration directly mutates SQLite rows and the function exposes only the final total; observing a single modeled step requires refactoring the loop and transactional operations."
    ),
    hook!(
        "isReferenced",
        "payload::release_scope",
        "payload::release_scope: reference predicates are inline as SQL NOT EXISTS subqueries over execution, nested invocation, and payload-reference tables; exposing a modeled predicate requires separating database lookup from the decision."
    ),
    hook!(
        "eraseFamily",
        "payload::delete_family",
        "payload::delete_family: deletion iterates SQL mutations after transaction-bound veto queries; exposing intermediate model erasure requires separating those transitions from transaction execution."
    ),
    hook!(
        "deleteFamily",
        "payload::delete_family",
        "payload::delete_family: deletion and reference cleanup are transactional SQL operations; a pure model transition requires separating state mutation from database execution."
    ),
    hook!(
        "admitsGitRecovery",
        "noko_store_sqlite::git_lineage::adopt_recovery",
        "noko_store_sqlite::git_lineage::adopt_recovery checks persisted root binding and snapshots while creating a claim in a transaction; extracting an admission decision requires separating database reads and mutations."
    ),
    hook!(
        "decideGitRecovery",
        "noko_store_sqlite::git_lineage::settle_adopted",
        "noko_store_sqlite::git_lineage::settle_adopted rejects ambiguous outcomes and settles claims and snapshots transactionally; adopt_recovery is a distinct earlier claim stage. Exposing the modeled settlement transition requires separating disposition and proof checks from SQLite mutations."
    ),
    hook!(
        "admitsDirectRoute",
        "SqliteStore::record_claimed_direct_route",
        "SqliteStore::record_claimed_direct_route: admission is coupled to claimed execution and persisted route records; extracting a model predicate requires separating transactional reads and mutations."
    ),
];
fn field<'a>(v: &'a Value, key: &str) -> Result<&'a Value, AdapterError> {
    v.get(key)
        .ok_or_else(|| AdapterError::Decode(format!("missing {key}")))
}
fn boolean(v: &Value, key: &str) -> Result<bool, AdapterError> {
    field(v, key)?
        .as_bool()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn number(v: &Value) -> Result<u32, AdapterError> {
    v.as_str()
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| AdapterError::Decode("u32".into()))
}
fn numbers(v: &Value) -> Result<Vec<u32>, AdapterError> {
    v.as_array()
        .ok_or_else(|| AdapterError::Decode("array".into()))?
        .iter()
        .map(number)
        .collect()
}
fn variant(s: &str) -> Value {
    json!({"kind":s,"fields":{}})
}
fn kind(v: &Value) -> Result<&str, AdapterError> {
    field(v, "kind")?
        .as_str()
        .ok_or_else(|| AdapterError::Decode("kind".into()))
}
fn status(v: &Value) -> Result<SessionStatus, AdapterError> {
    match kind(v)? {
        "created" => Ok(SessionStatus::Created),
        "running" => Ok(SessionStatus::Running),
        "suspended" => Ok(SessionStatus::Suspended),
        "completed" => Ok(SessionStatus::Completed),
        "failed" => Ok(SessionStatus::Failed),
        "cancelled" => Ok(SessionStatus::Cancelled),
        _ => Err(AdapterError::Decode("status".into())),
    }
}
fn snapshot(v: &Value) -> Result<SnapshotMeta, AdapterError> {
    let f = field(v, "failureKind")?;
    let failure_kind = if f.is_null() {
        None
    } else {
        Some(match kind(f)? {
            "stalled" => FailureKind::Stalled,
            "cancelled" => FailureKind::Cancelled,
            "other" => FailureKind::Unknown("other".into()),
            _ => return Err(AdapterError::Decode("failureKind".into())),
        })
    };
    let t = number(field(v, "updatedAt")?)?;
    Ok(SnapshotMeta {
        status: status(field(v, "status")?)?,
        failure_kind,
        updated_at: chrono::DateTime::from_timestamp(i64::from(t), 0)
            .ok_or_else(|| AdapterError::Decode("timestamp".into()))?,
    })
}
fn generation(_: &Value) -> Result<Value, AdapterError> {
    Ok(json!(policy::CURRENT_GENERATION.to_string()))
}
fn sources(_: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        policy::REGISTERED_SOURCES
            .iter()
            .map(u32::to_string)
            .collect::<Vec<_>>()
    ))
}
fn path(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(policy::has_complete_path(
        number(field(v, "stamped")?)?,
        number(field(v, "target")?)?,
        &numbers(field(v, "sources")?)?
    )))
}
fn discard(v: &Value) -> Result<Value, AdapterError> {
    if numbers(field(v, "sources")?)? != policy::REGISTERED_SOURCES {
        return Err(AdapterError::Domain("registered sources required".into()));
    }
    Ok(json!(policy::decide_discard(&SchemaProbe {
        writable: boolean(v, "writable")?,
        stamped: number(field(v, "stamped")?)?,
        has_definition_heads: boolean(v, "hasDefinitionHeads")?,
        has_qualifying_legacy_table: boolean(v, "hasQualifyingLegacyTable")?
    })))
}
fn terminal(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(status(field(v, "_a")?)?.is_terminal()))
}
fn terminal_write(v: &Value) -> Result<Value, AdapterError> {
    let stored = field(v, "stored")?;
    let input = TerminalWriteInput {
        has_attempt: boolean(v, "hasAttempt")?,
        stored: if stored.is_null() {
            None
        } else {
            Some(snapshot(stored)?)
        },
        incoming: snapshot(field(v, "incoming")?)?,
        pending_cancel: boolean(v, "pendingCancel")?,
        pending_handover: boolean(v, "pendingHandover")?,
        is_cancellation: boolean(v, "isCancellation")?,
    };
    let result = match policy::decide_terminal_write(&input) {
        Ok(()) => "allowed",
        Err(StoreError::CancellationPending) => "cancellationPending",
        Err(StoreError::TerminalSnapshotConflict) => "terminalSnapshotConflict",
        Err(e) => return Err(AdapterError::Rust(e.to_string())),
    };
    Ok(variant(result))
}
fn family(v: &Value) -> Result<Value, AdapterError> {
    let family = numbers(field(v, "family")?)?;
    let rows = field(v, "tbl")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("tbl".into()))?;
    let mut input = FamilyDeletionInput::default();
    for row in rows {
        let pair = row
            .as_array()
            .filter(|p| p.len() == 2)
            .ok_or_else(|| AdapterError::Decode("row".into()))?;
        let member = family.contains(&number(&pair[0])?);
        let data = &pair[1];
        input.running |= member && boolean(data, "running")?;
        input.pinned |= member && boolean(data, "pinned")?;
        input.externally_referenced |= !member
            && numbers(field(data, "references")?)?
                .iter()
                .any(|id| family.contains(id));
    }
    let out = match policy::decide_family_deletion(&input) {
        Ok(()) => "allowed",
        Err(StoreError::FamilyDeletionBlocked { reason }) => match reason.as_str() {
            "running" => "blockedRunning",
            "pinned" => "blockedPinned",
            "externally referenced" => "blockedExternalRef",
            _ => return Err(AdapterError::Rust(reason)),
        },
        Err(e) => return Err(AdapterError::Rust(e.to_string())),
    };
    Ok(variant(out))
}

fn fresh(v: &Value) -> Result<Value, AdapterError> {
    let f = field(v, "f")?;
    if boolean(f, "mainDbPresent")? || boolean(f, "walCommittedIntact")? {
        return Err(AdapterError::Domain(
            "only absent main and uncommitted sidecars".into(),
        ));
    }
    let wal = boolean(f, "walPresent")?;
    let shm = boolean(f, "shmPresent")?;
    let dir = tempfile::TempDir::new().map_err(|e| AdapterError::Rust(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    if wal {
        std::fs::write(dir.path().join("runtime-message-log.sqlite-wal"), [])
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    if shm {
        std::fs::write(dir.path().join("runtime-message-log.sqlite-shm"), [])
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let root = dir
        .path()
        .canonicalize()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let opened = noko_store_sqlite::schema::open(&root);
    if wal || shm {
        if !matches!(opened, Err(StoreError::OrphanSidecarsPresent { .. })) {
            return Err(AdapterError::Rust("orphan was not rejected".into()));
        }
        Ok(json!(false))
    } else {
        opened.map_err(|e| AdapterError::Rust(e.to_string()))?;
        Ok(json!(
            dir.path().join("runtime-message-log.sqlite").is_file()
        ))
    }
}

fn reopen_orphans(v: &Value) -> Result<Value, AdapterError> {
    let files = field(v, "files")?;
    let wal = boolean(files, "walPresent")?;
    let shm = boolean(files, "shmPresent")?;
    if boolean(v, "exclusiveDirectoryControl")?
        || boolean(files, "mainDbPresent")?
        || boolean(files, "walCommittedIntact")?
        || !(wal || shm)
    {
        return Err(AdapterError::Domain(
            "expected orphan sidecars without authority".into(),
        ));
    }
    for key in ["holdsLock", "privateRoot", "sidecarsVerified"] {
        boolean(v, key)?;
    }
    let faults = field(v, "faults")?;
    for key in ["mainUnlinkFails", "walUnlinkFails", "shmUnlinkFails"] {
        boolean(faults, key)?;
    }
    let dir = tempfile::TempDir::new().map_err(|e| AdapterError::Rust(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let main_path = dir.path().join("runtime-message-log.sqlite");
    let wal_path = dir.path().join("runtime-message-log.sqlite-wal");
    let shm_path = dir.path().join("runtime-message-log.sqlite-shm");
    if wal {
        std::fs::write(&wal_path, []).map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    if shm {
        std::fs::write(&shm_path, []).map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let root = dir
        .path()
        .canonicalize()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    if !matches!(
        noko_store_sqlite::schema::open(&root),
        Err(StoreError::OrphanSidecarsPresent { .. })
    ) {
        return Err(AdapterError::Rust("orphan was not rejected".into()));
    }
    for path in [&wal_path, &shm_path] {
        if path.exists()
            && !std::fs::read(path)
                .map_err(|e| AdapterError::Rust(e.to_string()))?
                .is_empty()
        {
            return Err(AdapterError::Rust("orphan sidecar contents changed".into()));
        }
    }
    Ok(json!([variant("noOp"), {
        "mainDbPresent": main_path.is_file(),
        "walPresent": wal_path.is_file(),
        "shmPresent": shm_path.is_file(),
        "walCommittedIntact": false
    }]))
}
