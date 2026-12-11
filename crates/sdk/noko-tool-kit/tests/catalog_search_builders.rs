use noko_tool_kit::{
    catalog::{Catalog, Operation, OperationKind, TypeRef},
    envelope::{Diagnostics, parse_cli_output},
    error::KitError,
    search::{MAX_SEARCH_PATTERN_BYTES, validate_search_pattern},
};

#[test]
fn type_reference_round_trip_and_invalid_double_non_null() {
    let t = TypeRef::parse("[String!]!").unwrap();
    assert_eq!(t.to_string(), "[String!]!");
    assert!(TypeRef::parse("String!!").is_err());
    assert!(TypeRef::parse("String\n").is_err());
}
#[test]
fn search_accepts_linear_time_regex_syntax() {
    for s in [
        "a*",
        "a+",
        "(a|b)",
        "(a)?",
        "(?i)a",
        "a{2}",
        "a??",
        "^get.*(User|Group)s?$",
        "\\w{5}",
        "[]a]",
        "abc|def?",
    ] {
        assert!(validate_search_pattern(s).is_ok(), "{s}");
    }
}

#[test]
fn search_rejects_unsupported_malformed_and_oversized_patterns() {
    let long = "a".repeat(MAX_SEARCH_PATTERN_BYTES + 1);
    for s in [
        "a\\1",
        "(?=a)",
        "[",
        "(",
        "a)",
        "a{1000}{1000}",
        "\\w{1000}",
        long.as_str(),
    ] {
        assert_eq!(
            validate_search_pattern(s),
            Err(KitError::InvalidSearchPattern(s.to_owned())),
            "{s}"
        );
    }
    assert!(validate_search_pattern(&long[1..]).is_ok());
}
#[test]
fn envelope_preserves_data_on_mixed_shapes() {
    let raw = r#"{"ok":false,"errors":[{"message":"bad"}],"data":{"n":1},"extensions":{"requestId":"req"}}"#;
    let envelope = parse_cli_output(raw, 7);
    assert_eq!(envelope.exit_code, 7);
    assert_eq!(envelope.raw_output, raw);
    assert_eq!(envelope.request_id.as_deref(), Some("req"));
    assert_eq!(envelope.errors.len(), 1);
    assert_eq!(envelope.data.unwrap()["n"], 1);
}
#[test]
fn diagnostics_are_bounded() {
    assert_eq!(
        Diagnostics::new(Some(99), Some(100_000)),
        Diagnostics::default()
    );
    assert_eq!(
        Diagnostics::new(Some(599), Some(99_999)).http_status,
        Some(599)
    );
}
#[test]
fn operation_lookup_is_kind_scoped() {
    let catalog = Catalog {
        provider: "p".into(),
        tier: "reader".into(),
        operations: vec![Operation {
            name: "same".into(),
            kind: OperationKind::Query,
            description: None,
            args: vec![],
            result_type: Some(TypeRef::Named("String".into())),
        }],
        types: vec![],
    };
    assert!(catalog.operation(OperationKind::Query, "same").is_some());
    assert!(catalog.operation(OperationKind::Mutation, "same").is_none());
}
