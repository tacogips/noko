//! Pure five-lane board projection.
use std::cmp::Ordering;

/// Board lane assigned to an input.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BoardLane {
    NeedsYou,
    InProgress,
    Waiting,
    Planned,
    Closed,
}
/// Drone state relevant to board projection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DroneState {
    NeedsYou,
    Running,
    Waiting,
    Planned,
    Closed,
}
/// Inputs have a unique identity within their kind.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum BoardKind {
    Drone,
    Request,
    Suggestion,
    Job,
}
/// Source and state for one board item.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BoardSource {
    Drone(DroneState),
    PendingRequest,
    AcceptedSuggestion,
    ActiveJob,
}
impl BoardSource {
    fn kind(self) -> BoardKind {
        match self {
            Self::Drone(_) => BoardKind::Drone,
            Self::PendingRequest => BoardKind::Request,
            Self::AcceptedSuggestion => BoardKind::Suggestion,
            Self::ActiveJob => BoardKind::Job,
        }
    }
    fn lane(self) -> BoardLane {
        match self {
            Self::Drone(DroneState::NeedsYou) | Self::PendingRequest => BoardLane::NeedsYou,
            Self::Drone(DroneState::Running) | Self::ActiveJob => BoardLane::InProgress,
            Self::Drone(DroneState::Waiting) => BoardLane::Waiting,
            Self::Drone(DroneState::Planned) | Self::AcceptedSuggestion => BoardLane::Planned,
            Self::Drone(DroneState::Closed) => BoardLane::Closed,
        }
    }
}
/// Item data; times are Unix milliseconds. `observed_at` is supplied by the caller.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BoardInput {
    pub id: String,
    pub source: BoardSource,
    pub pinned: bool,
    pub manual_order: Option<i64>,
    pub last_activity_at: i64,
    pub observed_at: i64,
}
/// A projected item with virtual settlement information.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BoardItem {
    pub input: BoardInput,
    pub settled_by: Option<&'static str>,
}
/// Fixed lane order; `closed_total` includes items omitted by the cap.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Board {
    pub needs_you: Vec<BoardItem>,
    pub in_progress: Vec<BoardItem>,
    pub waiting: Vec<BoardItem>,
    pub planned: Vec<BoardItem>,
    pub closed: Vec<BoardItem>,
    pub closed_total: usize,
}
fn compare(a: &BoardInput, b: &BoardInput) -> Ordering {
    b.pinned
        .cmp(&a.pinned)
        .then_with(|| match (a.manual_order, b.manual_order) {
            (Some(x), Some(y)) => x.cmp(&y),
            (Some(_), None) => Ordering::Less,
            (None, Some(_)) => Ordering::Greater,
            (None, None) => Ordering::Equal,
        })
        .then_with(|| b.last_activity_at.cmp(&a.last_activity_at))
        .then_with(|| a.id.cmp(&b.id))
        .then_with(|| a.source.kind().cmp(&b.source.kind()))
}
/// Strict ordering; corresponds to `board_itemLt_irrefl`, `board_itemLt_trans`,
/// and `board_itemLt_pinned_first` in the formal model.
#[must_use]
pub fn item_lt(a: &BoardInput, b: &BoardInput) -> bool {
    compare(a, b).is_lt()
}
/// Stateless projector.
pub struct BoardProjector;
impl BoardProjector {
    #[must_use]
    pub fn project(inputs: &[BoardInput]) -> Board {
        let mut board = Board::default();
        for input in inputs {
            let lane = input.source.lane();
            let settled_by = (lane == BoardLane::Closed
                && input.observed_at.saturating_sub(input.last_activity_at)
                    >= 7 * 24 * 60 * 60 * 1000)
                .then_some("auto");
            let item = BoardItem {
                input: input.clone(),
                settled_by,
            };
            match lane {
                BoardLane::NeedsYou => &mut board.needs_you,
                BoardLane::InProgress => &mut board.in_progress,
                BoardLane::Waiting => &mut board.waiting,
                BoardLane::Planned => &mut board.planned,
                BoardLane::Closed => &mut board.closed,
            }
            .push(item);
        }
        board.closed_total = board.closed.len();
        // Retention is by most recent terminal activity, independent of display order.
        board.closed.sort_by(|a, b| {
            b.input
                .last_activity_at
                .cmp(&a.input.last_activity_at)
                .then_with(|| compare(&a.input, &b.input))
        });
        board.closed.truncate(20);
        for lane in [
            &mut board.needs_you,
            &mut board.in_progress,
            &mut board.waiting,
            &mut board.planned,
            &mut board.closed,
        ] {
            lane.sort_by(|a, b| compare(&a.input, &b.input));
        }
        board
    }
}
