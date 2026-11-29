use noko_work::{
    dispatch::TaskDispatcher,
    handover::brief::{BriefInput, render_brief},
    ids::TaskId,
};

#[test]
fn preview_missing_database_creates_nothing() {
    let temp = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let root = temp.path().canonicalize().unwrap().join("missing");
    let dispatcher = TaskDispatcher::new(&root);
    assert!(
        dispatcher
            .preview(&TaskId::new("task-1").unwrap())
            .unwrap()
            .is_none()
    );
    assert!(!root.exists());
    assert_eq!(std::fs::read_dir(temp.path()).unwrap().count(), 0);
}

#[test]
fn brief_is_deterministic_and_bounded() {
    let input = BriefInput {
        title: "Task".into(),
        instruction: "Continue".into(),
        progress: vec!["first".into(), "second".into()],
        remaining_steps: vec!["next".into()],
    };
    let brief = render_brief(&input).unwrap();
    assert_eq!(
        brief,
        "# Task\n\nContinue\n\n## Progress\n- first\n- second\n\n## Remaining steps\n- next\n"
    );
    let large = BriefInput {
        instruction: "a".repeat(65_536),
        ..BriefInput::default()
    };
    assert!(render_brief(&large).is_err());
}
