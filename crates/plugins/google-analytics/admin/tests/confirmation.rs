use noko_plugin_ganalytics_admin::confirm_delete;

#[test]
fn deletion_requires_exact_nonempty_target() {
    assert!(confirm_delete("accounts/123", "accounts/123").is_ok());
    assert!(confirm_delete("accounts/123", "accounts/123 ").is_err());
    assert!(confirm_delete("accounts/123", "accounts/124").is_err());
    assert!(confirm_delete("", "").is_err());
}
