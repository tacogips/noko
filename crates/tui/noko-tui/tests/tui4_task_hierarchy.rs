use noko_tui::views::tasks_knowledge::{self, Task};
use ratatui::{Terminal, backend::TestBackend};

#[test]
fn board_groups_and_indents_tasks_and_handles_invalid_links() {
    let task = |id: &str, parent: Option<&str>, status: tasks_knowledge::KanbanStatus| Task {
        id: id.into(),
        parent: parent.map(str::to_owned),
        title: id.into(),
        status,
        ..Default::default()
    };
    let tasks = vec![
        task(
            "child",
            Some("parent"),
            tasks_knowledge::KanbanStatus::Blocked,
        ),
        task("parent", None, tasks_knowledge::KanbanStatus::Blocked),
        task(
            "orphan",
            Some("missing"),
            tasks_knowledge::KanbanStatus::Proposed,
        ),
        task(
            "cycle-a",
            Some("cycle-b"),
            tasks_knowledge::KanbanStatus::Blocked,
        ),
        task(
            "cycle-b",
            Some("cycle-a"),
            tasks_knowledge::KanbanStatus::Blocked,
        ),
    ];
    let mut terminal = Terminal::new(TestBackend::new(120, 20)).unwrap();
    terminal
        .draw(|frame| tasks_knowledge::render(frame, frame.area(), &tasks, &[], None))
        .unwrap();
    let buffer = terminal.backend().buffer();
    let rows: Vec<String> = (0..20)
        .map(|y| (0..120).map(|x| buffer[(x, y)].symbol()).collect())
        .collect();
    let row = |needle: &str| rows.iter().position(|line| line.contains(needle)).unwrap();
    assert!(row("[Proposed]") < row("orphan [Proposed]"));
    assert!(row("orphan [Proposed]") < row("[Blocked]"));
    assert!(row("[Blocked]") < row("parent [Blocked]"));
    assert_eq!(row("child [Blocked]"), row("parent [Blocked]") + 1);
    assert_eq!(
        rows[row("child [Blocked]")].find("child"),
        rows[row("parent [Blocked]")]
            .find("parent")
            .map(|index| index + 2)
    );
    assert!(rows.iter().any(|line| line.contains("cycle-a [Blocked]")));
    assert!(rows.iter().any(|line| line.contains("cycle-b [Blocked]")));
}
