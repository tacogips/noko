use noko_acp::types::shared::{ToolCallStatus, advance_tool_call, settle_open_tool_calls};
use proptest::prelude::*;

fn status() -> impl Strategy<Value = ToolCallStatus> {
    prop_oneof![
        Just(ToolCallStatus::Pending),
        Just(ToolCallStatus::InProgress),
        Just(ToolCallStatus::Paused),
        Just(ToolCallStatus::Completed),
        Just(ToolCallStatus::Failed),
        Just(ToolCallStatus::Cancelled),
        ".*".prop_map(ToolCallStatus::Other),
    ]
}

proptest! {
    #[test]
    fn status_advance_is_monotonic_and_terminal_is_stable(old in status(), next in status()) {
        let result = advance_tool_call(old.clone(), next);
        prop_assert!(result.rank() >= old.rank());
        if old.rank() == 2 {
            prop_assert_eq!(result, old);
        }
    }

    #[test]
    fn settlement_finishes_all_and_preserves_terminal(calls in prop::collection::vec(status(), 0..100), success in any::<bool>()) {
        let mut settled = calls.clone();
        settle_open_tool_calls(&mut settled, success);
        for (before, after) in calls.iter().zip(&settled) {
            prop_assert_eq!(after.rank(), 2);
            if before.rank() == 2 {
                prop_assert_eq!(before, after);
            } else if success {
                prop_assert_eq!(after, &ToolCallStatus::Completed);
            } else {
                prop_assert_eq!(after, &ToolCallStatus::Failed);
            }
        }
    }
}
