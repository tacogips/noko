use noko_dirtxn::dirtxn::*;

#[test]
fn terminal_phases_are_absorbing() {
    let phases = [
        TxnPhase::Preparing,
        TxnPhase::Prepared,
        TxnPhase::Committing,
        TxnPhase::LiveMoved,
        TxnPhase::Published,
        TxnPhase::Committed,
        TxnPhase::Failed,
        TxnPhase::Recovered,
    ];
    for terminal in [TxnPhase::Committed, TxnPhase::Failed, TxnPhase::Recovered] {
        for next in phases {
            assert!(!validate_transition(terminal, next));
        }
    }
    assert!(validate_transition(
        TxnPhase::Published,
        TxnPhase::Committed
    ));
    assert!(!validate_transition(
        TxnPhase::Published,
        TxnPhase::Recovered
    ));
}

#[test]
fn recovery_fails_closed_and_authenticates_terminal_sidecars() {
    use DirContent::*;
    let mut state = DiskState {
        live: Before,
        rollback: Absent,
        staging: After,
        stable_marker: MarkerState::Complete,
        active_marker: MarkerState::Complete,
    };
    assert_eq!(
        decide_recovery(TxnPhase::Committing, state),
        RecoveryAction::RollbackPreCommit
    );
    state.live = Absent;
    state.rollback = Before;
    assert_eq!(
        decide_recovery(TxnPhase::Committing, state),
        RecoveryAction::RestoreRollback
    );
    state.live = After;
    state.staging = Absent;
    assert_eq!(
        decide_recovery(TxnPhase::LiveMoved, state),
        RecoveryAction::RollForward
    );
    state.rollback = Absent;
    state.stable_marker = MarkerState::Absent;
    state.active_marker = MarkerState::SidecarOnly(true);
    assert_eq!(
        decide_recovery(TxnPhase::Committed, state),
        RecoveryAction::CleanupCommitted
    );
    state.active_marker = MarkerState::SidecarOnly(false);
    assert_eq!(
        decide_recovery(TxnPhase::Committed, state),
        RecoveryAction::NoActionAmbiguous
    );
    state.active_marker = MarkerState::RecordOnly;
    assert_eq!(
        decide_recovery(TxnPhase::Committed, state),
        RecoveryAction::NoActionAmbiguous
    );
    state.active_marker = MarkerState::NonRegular;
    assert_eq!(
        decide_recovery(TxnPhase::Committed, state),
        RecoveryAction::NoActionAmbiguous
    );
}

#[test]
fn registry_recovery_rejects_unauthenticated_state() {
    assert_eq!(
        decide_mutable_recovery(
            MutablePhase::ReplacementPublished,
            false,
            true,
            true,
            true,
            true
        ),
        RegistryRecovery::Ambiguous
    );
    assert_eq!(
        decide_mutable_deletion_recovery(
            MutablePhase::ReplacementPublished,
            true,
            false,
            true,
            true
        ),
        RegistryRecovery::Finish
    );
    assert_eq!(
        decide_consolidation_recovery(ConsolidationPhase::Committed, false, true, true),
        RegistryRecovery::Ambiguous
    );
}

#[test]
fn generation_chain_requires_contiguous_monotonic_records() {
    let first = GenerationRecord {
        sequence: 1,
        phase: TxnPhase::Preparing,
        verification: None,
        diagnostics: vec!["first".into()],
    };
    let second = GenerationRecord {
        sequence: 2,
        phase: TxnPhase::Prepared,
        verification: Some("ok".into()),
        diagnostics: vec!["first".into(), "second".into()],
    };
    assert!(valid_generation_chain(&[first.clone(), second.clone()]));
    let mut broken = second.clone();
    broken.sequence = 3;
    assert!(!valid_generation_chain(&[first.clone(), broken]));
    let mut broken = second;
    broken.diagnostics.clear();
    assert!(!valid_generation_chain(&[first, broken]));
}
