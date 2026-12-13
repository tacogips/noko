use noko_registry::coordinator::consolidate::{
    ConsolidationPhase as Phase, ConsolidationRecovery as Action, ReplacementState as Replacement,
    RollbackEvidence as Rollback, decide_consolidation_recovery as decide,
};

#[test]
fn consolidation_recovery_fails_closed_for_digest_mismatch_or_missing_backup() {
    for phase in [
        Phase::Prepared,
        Phase::ReplacementPublished,
        Phase::RetiringSources,
        Phase::Committed,
    ] {
        assert_eq!(
            decide(phase, Replacement::DigestMismatch, Rollback::Verified),
            Action::FailClosed
        );
        assert_eq!(
            decide(phase, Replacement::Unreadable, Rollback::Verified),
            Action::FailClosed
        );
        assert_eq!(
            decide(
                phase,
                Replacement::DigestMatches,
                Rollback::MissingOrInvalid
            ),
            Action::FinishRetiringSources
        );
    }
    assert_eq!(
        decide(
            Phase::Prepared,
            Replacement::Missing,
            Rollback::MissingOrInvalid
        ),
        Action::DiscardPrepared
    );
    for phase in [
        Phase::ReplacementPublished,
        Phase::RetiringSources,
        Phase::Committed,
    ] {
        assert_eq!(
            decide(phase, Replacement::Missing, Rollback::Verified),
            Action::RollBack
        );
        assert_eq!(
            decide(phase, Replacement::Missing, Rollback::MissingOrInvalid),
            Action::FailClosed
        );
    }
}

#[test]
fn coordinator_recovers_before_body_and_stops_on_failure() {
    use noko_flock::LockRegistry;
    use noko_registry::coordinator::Coordinator;
    use std::cell::Cell;

    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let catalog = root.join("catalog.lock");
    let activation = root.join("activation.lock");
    let registry = LockRegistry::new();
    let coordinator = Coordinator::new(&registry, &catalog, &activation);
    let state = Cell::new(0);
    let result = coordinator.coordinated(
        |held| {
            assert!(held.activation(&activation));
            state.set(1);
            Ok::<_, ()>(())
        },
        |held| {
            assert!(held.activation(&activation));
            assert_eq!(state.get(), 1);
            state.set(2);
            Ok::<_, ()>(())
        },
    );
    assert!(result.is_ok());
    assert_eq!(state.get(), 2);
    let result = coordinator.coordinated(
        |_| Err::<(), _>("recovery failed"),
        |_| {
            state.set(3);
            Ok(())
        },
    );
    assert!(result.is_err());
    assert_eq!(state.get(), 2);
}

#[test]
fn coordinator_holds_sorted_origin_locks_and_rejects_conflicting_duplicates() {
    use noko_flock::LockRegistry;
    use noko_registry::{coordinator::Coordinator, reglock::Held};
    use std::cell::Cell;

    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let catalog = root.join("catalog.lock");
    let activation = root.join("activation.lock");
    let a = root.join("a.lock");
    let b = root.join("b.lock");
    let registry = LockRegistry::new();
    let coordinator = Coordinator::new(&registry, &catalog, &activation);
    let called = Cell::new(false);
    coordinator
        .coordinated_with_origins(
            &[("b", &b), ("a", &a)],
            |_| Ok::<_, ()>(()),
            |_| {
                called.set(true);
                let other = LockRegistry::new();
                assert!(Held::new().acquire_origin(&other, "a", &a).is_err());
                assert!(Held::new().acquire_origin(&other, "b", &b).is_err());
                Ok(())
            },
        )
        .unwrap();
    assert!(called.get());
    called.set(false);
    let result = coordinator.coordinated_with_origins(
        &[("a", &a), ("a", &b)],
        |_| Ok::<_, ()>(()),
        |_| {
            called.set(true);
            Ok(())
        },
    );
    assert!(result.is_err());
    assert!(!called.get());
}
