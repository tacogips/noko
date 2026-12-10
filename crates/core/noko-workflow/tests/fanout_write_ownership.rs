use noko_workflow::fanout::{
    FanoutDeclaration, FanoutError, normalized_write_paths, validate_declaration,
};
use serde_json::json;

fn declaration(ownership: serde_json::Value) -> FanoutDeclaration {
    serde_json::from_value(json!({
        "groupId": "wave",
        "itemsFrom": "/items",
        "concurrency": 2,
        "writeOwnership": ownership
    }))
    .unwrap()
}

#[test]
fn disjoint_declaration_normalizes_and_orders_paths_and_directories() {
    let decl = declaration(json!({
        "mode": "disjoint-paths",
        "paths": ["z/file", "a//file"],
        "directories": ["middle/"]
    }));
    assert_eq!(validate_declaration(&decl), Ok(()));
    assert_eq!(
        normalized_write_paths(decl.write_ownership.as_ref().unwrap()).unwrap(),
        ["a/file", "middle", "z/file"]
    );
}

#[test]
fn disjoint_declaration_rejects_unsafe_and_overlapping_entries() {
    for paths in [json!([]), json!(["../outside"]), json!(["/absolute"])] {
        let decl = declaration(json!({"mode": "disjoint-paths", "paths": paths}));
        assert_eq!(
            validate_declaration(&decl),
            Err(FanoutError::InvalidWritePath)
        );
    }
    let decl = declaration(json!({
        "mode": "disjoint-paths", "paths": ["a/b"], "directories": ["a"]
    }));
    assert_eq!(
        validate_declaration(&decl),
        Err(FanoutError::OverlappingWritePaths)
    );
}

#[test]
fn change_tracking_inline_limit_accepts_only_inclusive_bounds() {
    for (limit, valid) in [(0, true), (1, true), (10_000, true), (10_001, false)] {
        let mut decl = declaration(json!({"mode": "shared-workspace"}));
        decl.change_tracking = Some(
            serde_json::from_value(json!({
                "pathsFrom": "/paths", "observationInlineLimit": limit
            }))
            .unwrap(),
        );
        assert_eq!(validate_declaration(&decl).is_ok(), valid, "limit {limit}");
    }
}
