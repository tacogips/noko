#![forbid(unsafe_code)]
#[cfg(unix)]
mod unix {
    use noko_plugin_s3_credfile::load_inbound_file;
    use std::{fs, os::unix::fs::PermissionsExt};

    #[test]
    fn credential_file_validation_and_redaction() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("credentials.json");
        let valid = r#"{"version":1,"records":[{"accessKeyId":"id","secretAccessKey":"sentinel-secret-value","principalId":"principal"}]}"#;
        fs::write(&path, valid).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
        assert!(load_inbound_file(&path).is_err());
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        let store = load_inbound_file(&path).unwrap();
        assert!(!format!("{store:?}").contains("sentinel-secret-value"));
        fs::write(&path, valid.replace("\"version\":1", "\"version\":2")).unwrap();
        assert!(load_inbound_file(&path).is_err());
        fs::write(&path, valid.replace("sentinel-secret-value", "short")).unwrap();
        assert!(load_inbound_file(&path).is_err());
    }
    #[test]
    fn upstream_and_pagination_validate_keys() {
        use noko_plugin_s3_credfile::{load_pagination_file, load_upstream_file};
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("credentials.json");
        fs::write(
            &path,
            r#"{"version":1,"active":{"accessKeyId":"id","secretAccessKey":"0123456789abcdef"}}"#,
        )
        .unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        assert!(load_upstream_file(&path).is_ok());
        fs::write(&path, r#"{"version":1,"activeKeyId":"k1","keys":{"k1":"0000000000000000000000000000000000000000000000000000000000000000"}}"#).unwrap();
        let ring = load_pagination_file(&path).unwrap();
        assert_eq!(ring.keys.len(), 1);
        assert!(!format!("{ring:?}").contains("00000000"));
        fs::write(
            &path,
            r#"{"version":1,"activeKeyId":"missing","keys":{"k1":"short"}}"#,
        )
        .unwrap();
        assert!(load_pagination_file(&path).is_err());
    }
}
