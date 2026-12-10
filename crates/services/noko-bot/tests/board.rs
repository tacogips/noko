use noko_bot::board::{BoardInput, BoardProjector, BoardSource, DroneState, item_lt};

fn input(id: &str, source: BoardSource) -> BoardInput {
    BoardInput {
        id: id.into(),
        source,
        pinned: false,
        manual_order: None,
        last_activity_at: 0,
        observed_at: 0,
    }
}
#[test]
fn board_total_order_laws() {
    let mut items = Vec::new();
    for pin in [false, true] {
        for manual in [None, Some(0), Some(1)] {
            for time in [0, 1] {
                for id in ["a", "b"] {
                    for source in [BoardSource::ActiveJob, BoardSource::PendingRequest] {
                        let mut item = input(id, source);
                        item.pinned = pin;
                        item.manual_order = manual;
                        item.last_activity_at = time;
                        items.push(item);
                    }
                }
            }
        }
    }
    for a in &items {
        assert!(!item_lt(a, a));
        for b in &items {
            if a != b {
                assert!(item_lt(a, b) || item_lt(b, a));
            }
            if item_lt(a, b) {
                assert!(!item_lt(b, a));
            }
            for c in &items {
                if item_lt(a, b) && item_lt(b, c) {
                    assert!(item_lt(a, c));
                }
            }
        }
    }
}
#[test]
fn pinned_strictly_first() {
    let mut a = input("z", BoardSource::ActiveJob);
    a.pinned = true;
    let mut b = input("a", BoardSource::ActiveJob);
    b.manual_order = Some(0);
    b.last_activity_at = 100;
    assert!(item_lt(&a, &b));
}
#[test]
fn closed_capped_at_20_and_settles_after_7_days() {
    let mut items = Vec::new();
    for i in 0..25 {
        let mut item = input(&i.to_string(), BoardSource::Drone(DroneState::Closed));
        item.last_activity_at = i;
        item.observed_at = 7 * 24 * 60 * 60 * 1000 + 10;
        items.push(item);
    }
    let board = BoardProjector::project(&items);
    assert_eq!(board.closed_total, 25);
    assert_eq!(board.closed.len(), 20);
    assert!(board.closed.iter().all(|x| x.input.last_activity_at >= 5));
    assert!(
        board
            .closed
            .iter()
            .find(|x| x.input.last_activity_at == 10)
            .unwrap()
            .settled_by
            .is_some()
    );
    assert!(
        board
            .closed
            .iter()
            .find(|x| x.input.last_activity_at == 11)
            .unwrap()
            .settled_by
            .is_none()
    );
}
#[test]
fn each_input_in_exactly_one_lane() {
    let sources = [
        BoardSource::Drone(DroneState::NeedsYou),
        BoardSource::Drone(DroneState::Running),
        BoardSource::Drone(DroneState::Waiting),
        BoardSource::Drone(DroneState::Planned),
        BoardSource::Drone(DroneState::Closed),
        BoardSource::PendingRequest,
        BoardSource::AcceptedSuggestion,
        BoardSource::ActiveJob,
    ];
    let items: Vec<_> = sources
        .into_iter()
        .enumerate()
        .map(|(i, s)| input(&i.to_string(), s))
        .collect();
    let board = BoardProjector::project(&items);
    let lanes = [
        &board.needs_you,
        &board.in_progress,
        &board.waiting,
        &board.planned,
        &board.closed,
    ];
    for item in &items {
        assert_eq!(
            lanes
                .iter()
                .flat_map(|lane| lane.iter())
                .filter(|entry| entry.input.id == item.id)
                .count(),
            1
        );
    }
}
