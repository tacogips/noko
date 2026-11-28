
use super::*;
fn args(values: &[&str]) -> Vec<String> {
    values.iter().map(|s| (*s).to_owned()).collect()
}
#[test]
fn hosted_profile_selection_is_explicit_and_guarded() {
    let selected = selected_auth_profile(&args(&[
        "revoke",
        "--credential",
        "other",
        "--confirm-credential",
        "other",
    ]))
    .unwrap()
    .unwrap();
    assert_eq!(selected.as_str(), "other");
    assert!(
        selected_auth_profile(&args(&[
            "revoke",
            "--credential",
            "other",
            "--confirm-credential",
            "default"
        ]))
        .is_err()
    );
    assert!(
        selected_auth_profile(&args(&["login", "--profile", "a", "--credential", "b"])).is_err()
    );
}

#[test]
fn rejects_non_pageable_method_before_dispatch() {
    let version = DiscoveryVersion::V1;
    let get = noko_plugin_gocr_core::find_method(version, "projects.locations.operations.get")
        .unwrap()
        .unwrap();
    let list = noko_plugin_gocr_core::find_method(version, "projects.locations.processors.list")
        .unwrap()
        .unwrap();
    assert!(!get.is_pageable());
    assert!(list.is_pageable());
}

#[test]
fn pagination_and_wait_options_are_validated() {
    let options = parse_options(&args(&[
        "--all-pages",
        "--param",
        "field=a",
        "--param",
        "field=b",
    ]))
    .unwrap();
    assert!(options.all_pages);
    assert_eq!(options.params.len(), 2);
    assert!(parse_options(&args(&["--all-pages", "--wait"])).is_err());
    assert!(parse_options(&args(&["--wait", "--timeout", "NaN"])).is_err());
    assert!(parse_options(&args(&["--wait", "--poll-interval", "0"])).is_err());
}

#[test]
fn body_sources_reject_duplicate_and_shared_stdin() {
    assert!(
        parse_options(&args(&[
            "--body",
            "-",
            "--file",
            "-",
            "--mime-type",
            "text/plain"
        ]))
        .is_err()
    );
    assert!(parse_options(&args(&["--body", "a.json", "--body", "b.json"])).is_err());
    assert_eq!(
        parse_options(&args(&["--body", "a.json"]))
            .unwrap()
            .body_source
            .as_deref(),
        Some("a.json")
    );
}
