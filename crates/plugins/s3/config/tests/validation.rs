#![forbid(unsafe_code)]
use noko_plugin_s3_config::{FsInspector, S3Config};
use std::path::Path;
fn config() -> S3Config {
    serde_json::from_str(r#"{"listener":{"bindAddr":"127.0.0.1:9000","developmentPlaintext":true},"limits":{"maxHeaderBytes":1024,"maxObjectBytes":1024,"maxChunkBytes":128,"maxInFlightBytes":2048,"maxConcurrentRequests":2,"maxXmlBytes":1024},"addressingStyles":["path"],"backend":{"kind":"posix","rootDir":"/tmp/data","layoutPolicy":"managedPrivateLayout","durabilityMode":"strict"}}"#).unwrap()
}
#[test]
fn validates_defaults_and_plaintext_loopback() {
    let mut c = config();
    assert_eq!(c.limits.max_recovery_commits, 10_000);
    assert_eq!(c.accepted_sigv4_regions, ["us-east-1"]);
    assert!(c.validate().is_ok());
    c.listener.bind_addr = "0.0.0.0:9000".parse().unwrap();
    assert!(c.validate().is_err());
    c.listener.development_plaintext = false;
    assert!(c.validate().is_err());
}
#[test]
fn validates_bounds_and_filesystem() {
    let mut c = config();
    c.limits.max_chunk_bytes = 2048;
    assert!(c.validate().is_err());
    assert!(
        FsInspector
            .require_same_filesystem(Path::new("."), Path::new("."))
            .is_ok()
    );
    assert!(
        FsInspector
            .require_same_filesystem(Path::new("."), Path::new("nonexistent-directory"))
            .is_err()
    );
}

#[cfg(unix)]
#[test]
fn filesystem_inspection_rejects_symlinks() {
    use std::{fs, os::unix::fs::symlink};
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().canonicalize().unwrap();
    let first = base.join("first");
    let second = base.join("second");
    fs::create_dir(&first).unwrap();
    fs::create_dir(&second).unwrap();
    let link = base.join("link");
    symlink("first", &link).unwrap();
    assert!(FsInspector.require_same_filesystem(&first, &second).is_ok());
    assert!(FsInspector.require_same_filesystem(&first, &link).is_err());
}

#[test]
fn validates_typed_security_configuration() {
    let mut c = config();
    c.credentials.inbound_file = Some("inbound.json".into());
    c.credentials.pagination_file = Some("pagination.json".into());
    c.authorization = serde_json::from_str(r#"{"grants":[{"principal":"reader","operation":"getObject","bucket":"bucket","keyPrefix":"public/"}]}"#).unwrap();
    assert!(c.validate().is_ok());
    c.authorization.grants[0].bucket = "INVALID".into();
    assert!(c.validate().is_err());
    c.authorization.grants.clear();
    c.credentials.inbound_file = Some("".into());
    assert!(c.validate().is_err());
    assert!(
        serde_json::from_str::<noko_plugin_s3_config::AuthorizationConfig>(
            r#"{"grants":[{"principal":"p","operation":"missing","bucket":"bucket"}]}"#
        )
        .is_err()
    );
    assert!(
        serde_json::from_str::<noko_plugin_s3_config::CredentialsConfig>(r#"{"secret":"inline"}"#)
            .is_err()
    );
    assert!(
        serde_json::from_str::<noko_plugin_s3_config::HealthConfig>(r#"{"enabled":"yes"}"#)
            .is_err()
    );
}

#[test]
fn validates_backend_values_without_accessing_filesystem() {
    use noko_plugin_s3_config::{BackendConfig, SmbBackendConfig, UpstreamBackendConfig};
    let mut c = config();
    c.backend = BackendConfig::S3(UpstreamBackendConfig {
        endpoint: "https://storage.example.test".into(),
        region: "us-east-1".into(),
        ca_cert_path: None,
        staging_dir: "staging".into(),
    });
    assert!(c.validate().is_ok());
    if let BackendConfig::S3(backend) = &mut c.backend {
        backend.endpoint = "https://user:password@storage.example.test".into();
    }
    assert!(c.validate().is_err());
    c.backend = BackendConfig::Samba(SmbBackendConfig {
        server: "server".into(),
        share: "".into(),
        domain: None,
        root_prefix: "".into(),
    });
    assert!(c.validate().is_err());
}

#[cfg(unix)]
#[test]
fn load_from_path_enforces_private_file_and_valid_configuration() {
    use noko_plugin_s3_config::{ConfigError, load_from_path};
    use std::{
        fs,
        os::unix::fs::{PermissionsExt, symlink},
    };

    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().canonicalize().unwrap();
    let path = base.join("config.json");
    let link = base.join("config-link.json");
    let original = config();
    fs::write(&path, serde_json::to_vec(&original).unwrap()).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    let loaded = load_from_path(&path).unwrap();
    assert_eq!(loaded.listener.bind_addr, original.listener.bind_addr);
    assert_eq!(
        loaded.limits.max_object_bytes,
        original.limits.max_object_bytes
    );

    fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(matches!(load_from_path(&path), Err(ConfigError::File)));
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    symlink("config.json", &link).unwrap();
    assert!(matches!(load_from_path(&link), Err(ConfigError::File)));

    fs::write(&path, b"{").unwrap();
    assert!(matches!(load_from_path(&path), Err(ConfigError::Invalid)));
    let mut invalid = original;
    invalid.listener.bind_addr = "0.0.0.0:9000".parse().unwrap();
    fs::write(&path, serde_json::to_vec(&invalid).unwrap()).unwrap();
    assert!(matches!(load_from_path(&path), Err(ConfigError::Invalid)));
}

#[test]
fn upstream_endpoint_requires_secure_origin() {
    use noko_plugin_s3_config::{BackendConfig, UpstreamBackendConfig};
    let mut c = config();
    for (endpoint, expected) in [
        ("https://storage.example.test/path", true),
        ("http://127.0.0.1:9000", true),
        ("http://localhost:9000", false),
        ("http://storage.example.test", false),
        ("https://@storage.example.test", false),
        ("https://user@storage.example.test", false),
        ("https://storage.example.test?token=x", false),
        ("https://storage.example.test#fragment", false),
    ] {
        c.backend = BackendConfig::S3(UpstreamBackendConfig {
            endpoint: endpoint.into(),
            region: "us-east-1".into(),
            ca_cert_path: None,
            staging_dir: "staging".into(),
        });
        assert_eq!(c.validate().is_ok(), expected, "{endpoint}");
    }
}
