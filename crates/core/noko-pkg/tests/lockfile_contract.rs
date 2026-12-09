use noko_pkg::lockfile::LockFile;

const DIGEST: &str = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const CURRENT: &str = r#"{"lockfileVersion":1,"generatedBy":"noko","packages":{"alpha":{"name":"alpha","version":"1","kind":"workflow","integrity":{"algorithm":"sha256","format":"noko-pkg-sha256-v1","digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"source":{"kind":"archive","reference":"archive.nokopkg","archiveDigest":"sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","archiveDigestAlgorithm":"sha256"},"dependencies":["z","a"],"plugins":[{"name":"z","version":"1"},{"name":"a","version":"1"}]}}}"#;
const UNPINNED: &str = r#"{"lockfileVersion":1,"generatedBy":"other","packages":{"alpha":{"name":"alpha","kind":"node-addon","source":{"kind":"github","gitRevision":"0123456789012345678901234567890123456789"},"dependencies":[],"addons":[{"name":"aliased","version":"1"}]}}}"#;

#[test]
fn deterministic_current_and_trusted_digest() {
    let lock = LockFile::decode(CURRENT.as_bytes()).unwrap();
    let entry = &lock.packages["alpha"];
    assert_eq!(entry.trusted_digest().unwrap(), DIGEST);
    assert!(entry.verify_digest(DIGEST).is_ok());
    assert!(entry.verify_digest("sha256:wrong").is_err());
    let canonical = lock.canonical_bytes().unwrap();
    assert_eq!(
        canonical,
        LockFile::decode(&canonical)
            .unwrap()
            .canonical_bytes()
            .unwrap()
    );
    let expected = r#"{"generatedBy":"noko","lockfileVersion":1,"packages":{"alpha":{"dependencies":["a","z"],"integrity":{"algorithm":"sha256","digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","format":"noko-pkg-sha256-v1"},"kind":"workflow","name":"alpha","plugins":[{"name":"a","version":"1"},{"name":"z","version":"1"}],"source":{"archiveDigest":"sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","archiveDigestAlgorithm":"sha256","kind":"Archive","reference":"archive.nokopkg"},"version":"1"}}}"#;
    assert_eq!(canonical, expected.as_bytes());
    let text = String::from_utf8(canonical).unwrap();
    assert!(text.contains("\"dependencies\":[\"a\",\"z\"]"));
    assert!(text.contains("\"plugins\":[{\"name\":\"a\""));
}

#[test]
fn unpinned_entries_do_not_grant_digest_trust() {
    let lock = LockFile::decode(UNPINNED.as_bytes()).unwrap();
    assert_eq!(lock.packages["alpha"].source.kind, "github");
    assert_eq!(lock.packages["alpha"].plugins[0].name, "aliased");
    assert!(lock.packages["alpha"].trusted_digest().is_err());
    let current = String::from_utf8(lock.canonical_bytes().unwrap()).unwrap();
    assert!(current.contains("\"generatedBy\":\"noko\""));
    assert!(current.contains("\"plugins\":"));
    assert!(!current.contains("\"addons\":"));
}

#[test]
fn retired_checksum_fields_are_rejected() {
    for field in ["checksum", "checksumAlgorithm"] {
        let mut wire: serde_json::Value = serde_json::from_str(CURRENT).unwrap();
        wire["packages"]["alpha"][field] = "md5".into();
        let error = LockFile::decode(&serde_json::to_vec(&wire).unwrap()).unwrap_err();
        assert!(
            error
                .to_string()
                .contains(&format!("unknown field `{field}`")),
            "{error}"
        );
    }
}

#[test]
fn duplicate_keys_and_bad_version_are_rejected() {
    assert!(
        LockFile::decode(
            br#"{"lockfileVersion":1,"lockfileVersion":1,"generatedBy":"noko","packages":{}}"#
        )
        .is_err()
    );
    assert!(
        LockFile::decode(br#"{"lockfileVersion":2,"generatedBy":"noko","packages":{}}"#).is_err()
    );
}

#[test]
fn unknown_fields_are_rejected_at_every_lockfile_level() {
    for source in [CURRENT, UNPINNED] {
        let valid: serde_json::Value = serde_json::from_str(source).unwrap();
        let plugins = if valid["packages"]["alpha"].get("plugins").is_some() {
            "plugins"
        } else {
            "addons"
        };
        let levels = [
            String::new(),
            "/packages/alpha".into(),
            "/packages/alpha/source".into(),
            format!("/packages/alpha/{plugins}/0"),
        ];
        for level in levels {
            let mut tampered = valid.clone();
            tampered
                .pointer_mut(&level)
                .and_then(serde_json::Value::as_object_mut)
                .unwrap()
                .insert("unexpected".into(), true.into());
            let error = LockFile::decode(&serde_json::to_vec(&tampered).unwrap()).unwrap_err();
            assert!(
                error.to_string().contains("unknown field `unexpected`"),
                "{level:?}: {error}"
            );
        }
    }
}
