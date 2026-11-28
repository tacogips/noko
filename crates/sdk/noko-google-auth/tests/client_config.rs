use noko_google_auth::client_config::{
    ValidatedRedirectUri, validate_desktop_gcloud_client, validate_full_client,
};

#[test]
fn desktop_schema_and_endpoints_are_checked() {
    assert!(validate_desktop_gcloud_client(br#"{"installed":{"client_id":"abc"}}"#).is_ok());
    for value in [
        br#"{"installed":{"client_id":"abc","auth_uri":"https://evil.example"}}"#.as_slice(),
        br#"{"installed":{"client_id":"abc","token_uri":"https://evil.example"}}"#,
        br#"{"installed":{"client_id":"abc"},"web":null}"#,
        br#"{"installed":null}"#,
    ] {
        assert!(validate_desktop_gcloud_client(value).is_err());
    }
    assert!(validate_desktop_gcloud_client(&vec![b' '; 1_048_577]).is_err());
}

#[test]
fn full_client_requires_exclusive_root_and_allowed_endpoints() {
    let full = br#"{"installed":{"client_id":"abc","auth_uri":"https://accounts.google.com/o/oauth2/auth","token_uri":"https://oauth2.googleapis.com/token","redirect_uris":["http://127.0.0.1:8080/callback"]}}"#;
    assert!(validate_full_client(full).is_ok());
    assert!(validate_full_client(br#"{"installed":null,"web":null}"#).is_err());
    assert!(validate_full_client(br#"{"web":{"client_id":"abc","auth_uri":"https://example.org/","token_uri":"https://oauth2.googleapis.com/token","redirect_uris":["https://example.org/callback"],"client_secret":"secret"}}"#).is_err());
}

#[test]
fn redirect_validation_rejects_ambiguous_and_non_loopback_inputs() {
    assert!(ValidatedRedirectUri::parse("http://127.0.0.1:8080/callback").is_ok());
    assert!(ValidatedRedirectUri::parse("https://example.org/callback").is_ok());
    for input in [
        "http://example.org/callback",
        "http://localhost/callback",
        "https://user@example.org/",
        "https://example.org/?x=1",
        "https://example.org/#x",
        "https://example.org/%2f",
        "https://example.org:0/",
        "https://example.org/é",
    ] {
        assert!(ValidatedRedirectUri::parse(input).is_err(), "{input}");
    }
}
