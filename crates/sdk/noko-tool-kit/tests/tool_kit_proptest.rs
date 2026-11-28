use noko_tool_kit::{
    catalog::TypeRef,
    envelope::{Diagnostics, parse_cli_output},
    search::validate_search_pattern,
};
use proptest::prelude::*;

fn type_ref() -> impl Strategy<Value = TypeRef> {
    "[A-Za-z_][A-Za-z0-9_]{0,12}"
        .prop_map(TypeRef::Named)
        .prop_recursive(5, 64, 4, |inner| {
            prop_oneof![
                inner.clone().prop_map(|t| TypeRef::List(Box::new(t))),
                inner
                    .prop_filter("avoid double non-null", |t| !matches!(
                        t,
                        TypeRef::NonNull(_)
                    ))
                    .prop_map(|t| TypeRef::NonNull(Box::new(t))),
            ]
        })
}
proptest! {
    #[test]
    fn type_reference_round_trips(ty in type_ref()) {
        let encoded = ty.to_string();
        prop_assert_eq!(TypeRef::parse(&encoded), Ok(ty));
    }
    #[test]
    fn admitted_search_patterns_always_compile(pattern in ".{0,300}") {
        if validate_search_pattern(&pattern).is_ok() {
            prop_assert!(pattern.len() <= 256);
            prop_assert!(regex::Regex::new(&pattern).is_ok());
        }
    }
    #[test]
    fn forbidden_unbounded_patterns_are_rejected(prefix in "[a-z]{0,30}", suffix in "[a-z]{0,30}", op in prop_oneof![Just('*'), Just('+'), Just('{'), Just('}')]) {
        let pattern = format!("{prefix}{op}{suffix}");
        prop_assert!(validate_search_pattern(&pattern).is_err());
    }
    #[test]
    fn diagnostics_keep_only_in_range_values(http in any::<u16>(), provider in any::<u32>()) {
        let diagnostics = Diagnostics::new(Some(http), Some(provider));
        prop_assert_eq!(diagnostics.http_status, (100..=599).contains(&http).then_some(http));
        prop_assert_eq!(diagnostics.provider_error_code, (provider <= 99_999).then_some(provider));
    }
    #[test]
    fn mixed_output_degrades_and_preserves_raw_and_exit(message in ".{0,128}", exit in any::<i32>()) {
        let output = serde_json::json!({"ok": false, "errors": [{"message": message}], "data": {"x": 1}}).to_string();
        let parsed = parse_cli_output(&output, exit);
        prop_assert!(!parsed.errors.is_empty());
        prop_assert_eq!(parsed.exit_code, exit);
        prop_assert_eq!(parsed.raw_output, output);
    }
    #[test]
    fn non_object_output_degrades_and_preserves_raw_and_exit(value in any::<i64>(), exit in any::<i32>()) {
        let output = value.to_string();
        let parsed = parse_cli_output(&output, exit);
        prop_assert!(!parsed.errors.is_empty());
        prop_assert_eq!(parsed.exit_code, exit);
        prop_assert_eq!(parsed.raw_output, output);
    }
}
