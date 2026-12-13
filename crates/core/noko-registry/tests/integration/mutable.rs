use noko_registry::mutable::validate_workflow_id;

#[test]
fn mutable_new_workflow_id_enforces_d21_w6_09() {
    for id in ["a", "A0_-", &"x".repeat(128)] {
        assert!(validate_workflow_id(id).is_ok());
    }
    for id in [
        "",
        ".bad",
        "../x",
        ".registry-state",
        "a/b",
        "é",
        &"x".repeat(129),
    ] {
        assert!(validate_workflow_id(id).is_err());
    }
}
