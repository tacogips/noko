use super::*;

enum PendingRecord {
    Replace(Record),
    Delete(super::super::delete::Record),
    Register(super::super::registration::Record),
}
impl PendingRecord {
    fn workflow_id(&self) -> &str {
        match self {
            Self::Replace(record) => &record.workflow_id,
            Self::Delete(record) => &record.workflow_id,
            Self::Register(record) => &record.workflow_id,
        }
    }
}
/// Recover pending replacements while the catalog lock is held.
pub(in crate::mutable) fn recover_all(
    registry: &Root,
    state: &Root,
    owner: &MutableRegistry,
) -> Result<(), MutableError> {
    let names = state.names_at("transactions")?;
    if names.is_empty() {
        super::super::retirement::preflight_namespace(state, &[])?;
        return Ok(());
    }
    let transactions = state.open_dir("transactions")?;
    private_directory(&transactions)?;
    private_directory(&state.open_dir("staging")?)?;
    private_directory(&state.open_dir("backups")?)?;
    let locks = state.open_dir("locks")?;
    let mut records = Vec::new();
    let single = names.len() == 1;
    for name in names {
        let info = transactions.stat_at(&name)?.info;
        if info.kind != noko_fsafe::FileKind::Regular
            || info.uid != noko_fsafe::current_euid()
            || info.mode & 0o077 != 0
            || info.nlink != 1
        {
            return Err(MutableError::RecoveryRequired);
        }
        let raw = transactions.read_file(&name, 65536)?;
        let json: serde_json::Value = serde_json::from_slice(&raw)?;
        if json.get("schemaVersion").is_some() {
            // Validate legacy journal paths before attempting any recovery. Legacy
            // recovery is deliberately fail-closed until its topology is handled.
            super::riela::validate(&name, &raw)?;
            if !single {
                return Err(MutableError::RecoveryRequired);
            }
            super::riela::recover(registry, state, owner, &name, &raw)?;
            return Ok(());
        }
        if json
            .get("record")
            .and_then(|v| v.get("operation"))
            .and_then(|v| v.as_str())
            == Some("register")
        {
            let record = super::super::registration::decode(&name, &raw, owner)?;
            if records
                .iter()
                .any(|existing: &PendingRecord| existing.workflow_id() == record.workflow_id)
            {
                return Err(MutableError::RecoveryRequired);
            }
            records.push(PendingRecord::Register(record));
            continue;
        }
        if json
            .get("record")
            .and_then(|value| value.get("operation"))
            .and_then(|value| value.as_str())
            == Some("delete")
        {
            let record = super::super::delete::decode(&name, &raw)?;
            if records
                .iter()
                .any(|existing: &PendingRecord| existing.workflow_id() == record.workflow_id)
            {
                return Err(MutableError::RecoveryRequired);
            }
            records.push(PendingRecord::Delete(record));
            continue;
        }
        let envelope: Envelope = serde_json::from_slice(&raw)?;
        if serde_json::to_vec(&envelope)? != raw {
            return Err(MutableError::RecoveryRequired);
        }
        let record = envelope.record;
        if name != format!("{}.json", record.id)
            || uuid::Uuid::parse_str(&record.id)
                .ok()
                .map(|v| v.to_string())
                != Some(record.id.clone())
            || super::super::validate_workflow_id(&record.workflow_id).is_err()
            || record
                .operation
                .as_ref()
                .is_some_and(|op| super::super::pin_receipt::validate(op).is_err())
            || envelope.checksum != hex(&serde_json::to_vec(&record)?)
            || records
                .iter()
                .any(|existing: &PendingRecord| existing.workflow_id() == record.workflow_id)
        {
            return Err(MutableError::RecoveryRequired);
        }
        records.push(PendingRecord::Replace(record));
    }
    let proofs: Vec<_> = records
        .iter()
        .map(|record| match record {
            PendingRecord::Replace(r) => (r.id.as_str(), r.retirement.as_ref()),
            PendingRecord::Delete(r) => (r.id.as_str(), r.retirement.as_ref()),
            PendingRecord::Register(r) => (r.id.as_str(), r.retirement.as_ref()),
        })
        .collect();
    super::super::retirement::preflight_namespace(state, &proofs)?;
    records.sort_by_key(|record| owner.origin(record.workflow_id()));
    let activation = if records.iter().any(|record| {
        matches!(
            record,
            PendingRecord::Delete(_) | PendingRecord::Register(_)
        )
    }) {
        Some(super::super::delete::activation(owner, false)?)
    } else {
        None
    };
    let mut guards = Vec::new();
    for record in &records {
        let lock_name = format!(
            "{}.lock",
            hex(owner.origin(record.workflow_id()).as_bytes())
        );
        if !exists(&locks, &lock_name)? {
            return Err(MutableError::RecoveryRequired);
        }
        guards.push(lock(state, &format!("locks/{lock_name}"))?);
    }
    for record in &records {
        match record {
            PendingRecord::Replace(record) => {
                verify_history_binding(owner, state, record)?;
                observe(registry, state, record)?;
            }
            PendingRecord::Register(record) => super::super::registration::observe(
                registry,
                state,
                owner,
                activation.as_ref().ok_or(MutableError::RecoveryRequired)?,
                record,
            )?,
            PendingRecord::Delete(record) => super::super::delete::observe(
                registry,
                state,
                owner,
                activation.as_ref().ok_or(MutableError::RecoveryRequired)?,
                record,
            )?,
        }
    }
    // Older journals predate record-staging; create it only after preflight.
    ensure_layout(state)?;
    for record in &records {
        match record {
            PendingRecord::Replace(record) => {
                recover_one(registry, state, owner, record, &|_| Ok(()))?
            }
            PendingRecord::Register(record) => super::super::registration::recover(
                registry,
                state,
                owner,
                activation.as_ref().ok_or(MutableError::RecoveryRequired)?,
                record,
                &|_| Ok(()),
            )?,
            PendingRecord::Delete(record) => super::super::delete::recover(
                registry,
                state,
                owner,
                activation.as_ref().ok_or(MutableError::RecoveryRequired)?,
                record,
                &|_| Ok(()),
            )?,
        }
    }
    drop(guards);
    Ok(())
}
fn observe(
    registry: &Root,
    state: &Root,
    record: &Record,
) -> Result<RegistryRecovery, MutableError> {
    let source = match record.phase {
        MutableReplacePhase::CleanupRestored => "staging",
        MutableReplacePhase::CleanupPublished => "backups",
        _ => "",
    };
    super::super::retirement::observe(
        state,
        &record.id,
        source,
        record.retirement.as_ref(),
        !source.is_empty(),
    )?;
    let staging = state.open_dir("staging")?;
    let backups = state.open_dir("backups")?;
    let dest = exists(registry, &record.workflow_id)?;
    let stage = exists(&staging, &record.id)?;
    let backup = exists(&backups, &record.id)?;
    let live_digest = if dest {
        Some(transaction_digest(
            &registry.open_dir(&record.workflow_id)?,
        )?)
    } else {
        None
    };
    let stage_ok = !stage || transaction_digest(&staging.open_dir(&record.id)?)? == record.after;
    let backup_ok = !backup || transaction_digest(&backups.open_dir(&record.id)?)? == record.before;
    let replacement = live_digest.as_deref() == Some(record.after.as_str()) && !stage;
    let live_ok = !dest || live_digest.as_deref() == Some(record.before.as_str()) || replacement;
    let before_live = live_digest.as_deref() == Some(record.before.as_str());
    let reachable = match record.phase {
        MutableReplacePhase::Prepared => stage && dest && before_live && !backup,
        MutableReplacePhase::MovingOriginal => {
            stage && ((dest && before_live && !backup) || (!dest && backup))
        }
        MutableReplacePhase::OriginalBackedUp => stage && !dest && backup,
        MutableReplacePhase::PublishingReplacement => {
            (stage && !dest && backup) || (!stage && replacement && backup)
        }
        MutableReplacePhase::ReplacementPublished => !stage && replacement && backup,
        MutableReplacePhase::CleanupRestored => dest && before_live && !backup,
        MutableReplacePhase::CleanupPublished => dest && replacement && !stage,
        MutableReplacePhase::ReplacementRenamed
        | MutableReplacePhase::ReceiptPublished
        | MutableReplacePhase::RetirementPrepared
        | MutableReplacePhase::RetirementRenamed
        | MutableReplacePhase::RetirementRemoved => false,
    };
    if matches!(
        record.phase,
        MutableReplacePhase::CleanupRestored | MutableReplacePhase::CleanupPublished
    ) {
        if !(reachable && stage_ok && backup_ok && live_ok) {
            return Err(MutableError::RecoveryRequired);
        }
        check_receipt(
            state,
            record,
            record.phase == MutableReplacePhase::CleanupPublished,
        )?;
        return Ok(RegistryRecovery::Finish);
    }
    let matches = reachable && stage_ok && backup_ok && live_ok && (stage || replacement);
    let action = decide_mutable_recovery(
        record
            .phase
            .decision()
            .ok_or(MutableError::RecoveryRequired)?,
        matches,
        true,
        dest,
        backup,
        replacement,
    );
    if action == RegistryRecovery::Ambiguous {
        return Err(MutableError::RecoveryRequired);
    }
    check_receipt(state, record, action == RegistryRecovery::Finish)?;
    Ok(action)
}
fn receipt(record: &Record, operation: &super::super::PinOperation) -> super::super::PinReceipt {
    super::super::PinReceipt {
        operation: operation.clone(),
        transaction_id: record.id.clone(),
        workflow_id: record.workflow_id.clone(),
        after: record.after.clone(),
    }
}
fn check_receipt(state: &Root, record: &Record, finish: bool) -> Result<(), MutableError> {
    if let Some(op) = &record.operation {
        let found = super::super::pin_receipt::read(state, op)
            .map_err(|_| MutableError::RecoveryRequired)?;
        if found
            .as_ref()
            .is_some_and(|r| !finish || *r != receipt(record, op))
            || (record.phase == MutableReplacePhase::CleanupPublished && found.is_none())
        {
            return Err(MutableError::RecoveryRequired);
        }
    }
    Ok(())
}
pub(super) fn recover_one(
    registry: &Root,
    state: &Root,
    owner: &MutableRegistry,
    record: &Record,
    hook: &impl Fn(MutableReplacePhase) -> Result<(), MutableError>,
) -> Result<(), MutableError> {
    let action = observe(registry, state, record)?;
    verify_history_binding(owner, state, record)?;
    if record.history
        && action == RegistryRecovery::Finish
        && record.phase != MutableReplacePhase::CleanupRestored
    {
        super::super::history::capture(
            (&owner.history_home, owner.clock.as_ref()),
            &owner.directory,
            registry,
            state,
            &record.workflow_id,
            &record.id,
            false,
        )?;
        verify_history_binding(owner, state, record)?;
    }
    if action == RegistryRecovery::Finish
        && record.phase != MutableReplacePhase::CleanupRestored
        && let Some(op) = &record.operation
    {
        super::super::pin_receipt::publish(state, &receipt(record, op))
            .map_err(|_| MutableError::RecoveryRequired)?;
        hook(MutableReplacePhase::ReceiptPublished)?;
    }
    if action == RegistryRecovery::Restore {
        let mut restoring = record.clone();
        restoring.phase = MutableReplacePhase::MovingOriginal;
        persist(state, &restoring)?;
        registry.rename_exclusive(
            &format!(".registry-state/backups/{}", record.id),
            &record.workflow_id,
        )?;
        sync(registry, state)?;
    }
    let mut terminal = record.clone();
    if !matches!(
        record.phase,
        MutableReplacePhase::CleanupRestored | MutableReplacePhase::CleanupPublished
    ) {
        terminal.phase = if action == RegistryRecovery::Finish {
            MutableReplacePhase::CleanupPublished
        } else {
            MutableReplacePhase::CleanupRestored
        };
        persist(state, &terminal)?;
        hook(terminal.phase)?;
    }
    let source = if terminal.phase == MutableReplacePhase::CleanupPublished {
        "backups"
    } else {
        "staging"
    };
    if terminal.retirement.is_none() {
        terminal.retirement = super::super::retirement::proof(state, &terminal.id, source)?;
        if terminal.retirement.is_some() {
            persist(state, &terminal)?;
            hook(MutableReplacePhase::RetirementPrepared)?;
        }
    }
    if let Some(proof) = &terminal.retirement {
        super::super::retirement::remove(state, &terminal.id, source, proof, || {
            hook(MutableReplacePhase::RetirementRenamed)
        })?;
        hook(MutableReplacePhase::RetirementRemoved)?;
    }
    sync(registry, state)?;
    state.unlink_at(&format!("transactions/{}.json", record.id))?;
    state
        .open_dir("transactions")?
        .sync_dir(SyncMode::StandardFsync)?;
    Ok(())
}
