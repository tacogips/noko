use noko_mesh::heartbeat::{HeartbeatState, PeerHealth, Thresholds};

#[test]
fn offline_not_resurrected_by_ack() {
    let mut state = HeartbeatState {
        health: PeerHealth::Offline,
        pending_seq: Some(1),
        next_seq: 2,
    };
    state.on_ack(true, 1);
    assert_eq!(state.health, PeerHealth::Offline);
    assert_eq!(state.pending_seq, None);
}

#[test]
fn replayed_ack_ignored() {
    let mut state = HeartbeatState::default();
    let seq = state.next_probe();
    state.on_ack(true, seq);
    state.on_miss(Thresholds::default());
    let after_miss = state;
    state.on_ack(true, seq);
    assert_eq!(state, after_miss);
}

#[test]
fn wrong_seq_ack_ignored() {
    let mut state = HeartbeatState::default();
    let seq = state.next_probe();
    state.on_miss(Thresholds::default());
    let before = state;
    state.on_ack(true, seq + 1);
    assert_eq!(state, before);
    state.on_ack(false, seq);
    assert_eq!(state, before);
}

#[test]
fn suspected_never_regresses_on_miss() {
    let mut state = HeartbeatState {
        health: PeerHealth::Suspected { missed: 0 },
        ..HeartbeatState::default()
    };
    state.on_miss(Thresholds::default());
    assert_eq!(state.health, PeerHealth::Suspected { missed: 1 });
}

#[test]
fn missed_ticks_reach_offline() {
    let mut state = HeartbeatState::default();
    for expected in [
        PeerHealth::Online { missed: 1 },
        PeerHealth::Suspected { missed: 2 },
        PeerHealth::Suspected { missed: 3 },
        PeerHealth::Offline,
        PeerHealth::Offline,
    ] {
        state.on_miss(Thresholds::default());
        assert_eq!(state.health, expected);
    }
}

#[test]
fn invalid_thresholds_rejected() {
    assert!(Thresholds::new(0, 4).is_err());
    assert!(Thresholds::new(2, 2).is_err());
    assert!(Thresholds::new(4, 2).is_err());
    assert!(Thresholds::new(1, 2).is_ok());
}

#[test]
fn hello_reset_restores_online() {
    let mut state = HeartbeatState {
        health: PeerHealth::Offline,
        pending_seq: Some(7),
        next_seq: 8,
    };
    state.reset_after_hello();
    assert_eq!(state.health, PeerHealth::Online { missed: 0 });
    assert_eq!(state.pending_seq, None);
    assert_eq!(state.next_probe(), 8);
}
