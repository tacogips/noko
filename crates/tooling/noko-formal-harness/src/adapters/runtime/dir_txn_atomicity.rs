use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_dirtxn::dirtxn::{self as d, *};
use serde_json::{Value, json};

macro_rules! direct {
    ($name:literal, $call:ident) => {
        AdapterEntry {
            module: "Runtime.DirTxnAtomicity",
            function: $name,
            kind: AdapterKind::Direct { call: $call },
        }
    };
}
macro_rules! helper {
    ($name:literal, $by:literal) => {
        AdapterEntry {
            module: "Runtime.DirTxnAtomicity",
            function: $name,
            kind: AdapterKind::Exempt(Exemption::ModelHelper { covered_by: $by }),
        }
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    helper!("validTail", "validGenerationChain"),
    direct!("validGenerationChain", chain),
    AdapterEntry {
        module: "Runtime.DirTxnAtomicity",
        function: "clean",
        kind: AdapterKind::Exempt(Exemption::ModelFixture),
    },
    direct!("decideRecovery", recovery),
    AdapterEntry {
        module: "Runtime.DirTxnAtomicity",
        function: "applyRecovery",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-dirtxn",
            item: "noko_dirtxn::dirtxn::recovery::decide_recovery",
            why: "noko_dirtxn::dirtxn::recovery::decide_recovery: This model-only transition applies an action to symbolic disk state; production returns a recovery action and does not expose an equivalent state transition. A hook requires extracting filesystem recovery effects into a model-controlled transition; see P9-O3-HOOKS-R/decisions.md.",
        }),
    },
    direct!("decideDetachedRecovery", detached),
    direct!("decideMutableRecovery", mutable),
    direct!("decideMutableDeletionRecovery", deletion),
    direct!("decideConsolidationRecovery", consolidation),
    direct!("markerOK", marker_ok),
    direct!("TxnPhase.isTerminal", terminal),
    direct!("validateTransition", transition),
];
fn get<'a>(v: &'a Value, key: &str) -> Result<&'a Value, AdapterError> {
    v.get(key).ok_or_else(|| AdapterError::Decode(key.into()))
}
fn kind(v: &Value) -> Result<&str, AdapterError> {
    get(v, "kind")?
        .as_str()
        .ok_or_else(|| AdapterError::Decode("kind".into()))
}
fn boolean(v: &Value, key: &str) -> Result<bool, AdapterError> {
    get(v, key)?
        .as_bool()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn phase(v: &Value) -> Result<TxnPhase, AdapterError> {
    Ok(match kind(v)? {
        "preparing" => TxnPhase::Preparing,
        "prepared" => TxnPhase::Prepared,
        "committing" => TxnPhase::Committing,
        "liveMoved" => TxnPhase::LiveMoved,
        "published" => TxnPhase::Published,
        "committed" => TxnPhase::Committed,
        "failed" => TxnPhase::Failed,
        "recovered" => TxnPhase::Recovered,
        _ => return Err(AdapterError::Decode("phase".into())),
    })
}
fn mutable_phase(v: &Value) -> Result<MutablePhase, AdapterError> {
    Ok(match kind(v)? {
        "prepared" => MutablePhase::Prepared,
        "movingOriginal" => MutablePhase::MovingOriginal,
        "originalBackedUp" => MutablePhase::OriginalBackedUp,
        "publishingReplacement" => MutablePhase::PublishingReplacement,
        "replacementPublished" => MutablePhase::ReplacementPublished,
        _ => return Err(AdapterError::Decode("mutable phase".into())),
    })
}
fn content(v: &Value) -> Result<DirContent, AdapterError> {
    Ok(match kind(v)? {
        "absent" => DirContent::Absent,
        "before" => DirContent::Before,
        "after" => DirContent::After,
        "corrupt" => DirContent::Corrupt,
        _ => return Err(AdapterError::Decode("content".into())),
    })
}
fn marker(v: &Value) -> Result<MarkerState, AdapterError> {
    Ok(match kind(v)? {
        "absent" => MarkerState::Absent,
        "complete" => MarkerState::Complete,
        "recordOnly" => MarkerState::RecordOnly,
        "nonRegular" => MarkerState::NonRegular,
        "sidecarOnly" => {
            MarkerState::SidecarOnly(boolean(get(v, "fields")?, "digestMatchesOwner")?)
        }
        _ => return Err(AdapterError::Decode("marker".into())),
    })
}
fn variant(s: &str) -> Value {
    json!({"kind":s,"fields":{}})
}
fn action(a: RecoveryAction) -> Value {
    variant(match a {
        RecoveryAction::NoOp => "noOp",
        RecoveryAction::RollbackPreCommit => "rollbackPreCommit",
        RecoveryAction::RestoreRollback => "restoreRollback",
        RecoveryAction::RollForward => "rollForward",
        RecoveryAction::CleanupCommitted => "cleanupCommitted",
        RecoveryAction::CleanupFailed => "cleanupFailed",
        RecoveryAction::CleanupRecovered => "cleanupRecovered",
        RecoveryAction::NoActionAmbiguous => "ambiguousNoAction",
    })
}
fn registry(a: RegistryRecovery) -> Value {
    variant(match a {
        RegistryRecovery::Discard => "discard",
        RegistryRecovery::Restore => "restore",
        RegistryRecovery::Finish => "finish",
        RegistryRecovery::Ambiguous => "ambiguous",
    })
}
fn marker_ok(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(noko_dirtxn::formal_hooks::marker_ok_for_replay(
        boolean(v, "terminal")?,
        marker(get(v, "a")?)?,
    )))
}
fn terminal(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(phase(get(v, "a")?)?.is_terminal()))
}
fn transition(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(validate_transition(
        phase(get(v, "a")?)?,
        phase(get(v, "a_1")?)?
    )))
}
fn chain(v: &Value) -> Result<Value, AdapterError> {
    let records = get(v, "a")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("a".into()))?
        .iter()
        .map(|r| {
            let sequence = crate::canon::decode_u64(get(r, "sequence")?)
                .map_err(|_| AdapterError::Decode("sequence".into()))?;
            let verification = serde_json::from_value(get(r, "verification")?.clone())
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            let diagnostics = serde_json::from_value(get(r, "diagnostics")?.clone())
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            Ok(GenerationRecord {
                sequence,
                phase: phase(get(r, "phase")?)?,
                verification,
                diagnostics,
            })
        })
        .collect::<Result<Vec<_>, AdapterError>>()?;
    Ok(json!(valid_generation_chain(&records)))
}
fn recovery(v: &Value) -> Result<Value, AdapterError> {
    let x = get(v, "d")?;
    Ok(action(decide_recovery(
        phase(get(v, "p")?)?,
        DiskState {
            live: content(get(x, "live")?)?,
            rollback: content(get(x, "rollback")?)?,
            staging: content(get(x, "staging")?)?,
            stable_marker: marker(get(x, "stableMarker")?)?,
            active_marker: marker(get(x, "activeMarker")?)?,
        },
    )))
}
fn detached(v: &Value) -> Result<Value, AdapterError> {
    let s = get(v, "stored")?;
    let stored = if s.is_null() {
        None
    } else {
        Some(
            s.as_str()
                .ok_or_else(|| AdapterError::Decode("stored".into()))?,
        )
    };
    let expected = get(v, "expected")?
        .as_str()
        .ok_or_else(|| AdapterError::Decode("expected".into()))?;
    let actual = get(v, "actual")?
        .as_str()
        .ok_or_else(|| AdapterError::Decode("actual".into()))?;
    Ok(action(decide_detached_recovery(
        phase(get(v, "p")?)?,
        stored,
        expected,
        actual,
    )))
}
fn mutable(v: &Value) -> Result<Value, AdapterError> {
    Ok(registry(decide_mutable_recovery(
        mutable_phase(get(v, "p")?)?,
        boolean(v, "digestMatches")?,
        boolean(v, "hadOriginal")?,
        boolean(v, "destination")?,
        boolean(v, "backup")?,
        boolean(v, "replacement")?,
    )))
}
fn deletion(v: &Value) -> Result<Value, AdapterError> {
    Ok(registry(decide_mutable_deletion_recovery(
        mutable_phase(get(v, "p")?)?,
        boolean(v, "digestMatches")?,
        boolean(v, "original")?,
        boolean(v, "backup")?,
        boolean(v, "activationRemoved")?,
    )))
}
fn consolidation(v: &Value) -> Result<Value, AdapterError> {
    use noko_registry::coordinator::consolidate as c;
    let (p, cp) = match kind(get(v, "p")?)? {
        "prepared" => (
            d::ConsolidationPhase::Prepared,
            c::ConsolidationPhase::Prepared,
        ),
        "replacementPublished" => (
            d::ConsolidationPhase::ReplacementPublished,
            c::ConsolidationPhase::ReplacementPublished,
        ),
        "retiringSources" => (
            d::ConsolidationPhase::RetiringSources,
            c::ConsolidationPhase::RetiringSources,
        ),
        "committed" => (
            d::ConsolidationPhase::Committed,
            c::ConsolidationPhase::Committed,
        ),
        _ => return Err(AdapterError::Decode("consolidation phase".into())),
    };
    let digest = boolean(v, "digestMatches")?;
    let replacement = boolean(v, "replacement")?;
    let backups = boolean(v, "backups")?;
    let x = d::decide_consolidation_recovery(p, digest, replacement, backups);
    let state = if !digest {
        c::ReplacementState::DigestMismatch
    } else if replacement {
        c::ReplacementState::DigestMatches
    } else {
        c::ReplacementState::Missing
    };
    let evidence = if backups {
        c::RollbackEvidence::Verified
    } else {
        c::RollbackEvidence::MissingOrInvalid
    };
    let y = match c::decide_consolidation_recovery(cp, state, evidence) {
        c::ConsolidationRecovery::DiscardPrepared => RegistryRecovery::Discard,
        c::ConsolidationRecovery::RollBack => RegistryRecovery::Restore,
        c::ConsolidationRecovery::FinishRetiringSources => RegistryRecovery::Finish,
        c::ConsolidationRecovery::FailClosed => RegistryRecovery::Ambiguous,
    };
    if x != y {
        return Err(AdapterError::Rust(
            "consolidation implementations disagree".into(),
        ));
    }
    Ok(registry(y))
}
