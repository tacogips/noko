#![cfg(unix)]

use noko_pkg::{
    error::DecodeError,
    integrity::inspect_package,
    manifest::{
        INTEGRITY_FORMAT, ManifestError, ManifestSource, PackageKind, WorkflowManifest, read_root,
    },
    plugin_manifest::PluginManifest,
};
use serde_json::{Value, json};
use std::fs;

fn current() -> Value {
    json!({
        "name": "@owner/example",
        "version": "1.2.3",
        "integrity": {
            "algorithm": "sha256",
            "format": INTEGRITY_FORMAT,
            "digest": format!("sha256:{}", "a".repeat(64))
        }
    })
}

fn decode(value: &Value) -> Result<WorkflowManifest, ManifestError> {
    WorkflowManifest::decode(&serde_json::to_vec(value).unwrap(), ManifestSource::Noko)
}

#[test]
fn current_manifest_binds_complete_typed_metadata_and_omits_only_self_referential_fields() {
    let mut wire = current();
    let map = wire.as_object_mut().unwrap();
    map.extend(json!({
        "title":"Example",
        "description":"A package",
        "license":"MIT",
        "homepage": "https://example.invalid/pkg",
        "repository": "https://example.invalid/source",
        "registry": "upstream",
        "minimumRielaVersion": "0.1.0",
        "tags": [],
        "authors":["Author"],
        "examples":["sample"],
        "backends":["local"],
        "workflow":{"description":"Default"},
        "workflows":["selected/workflow.json", {"description":"Details","tags":[]}],
        "workflowDirectory":"flows",
        "skillDirectory":"skill",
        "addons":[{"name":"support","version":"1.0.0","sourcePath":"helpers",
                  "execution":{"kind":"declarative","entrypoint":"handlers/main"},
                  "capabilities":[{"name":"read","required":true,"scope":"project","reason":"fixture","defaultPolicy":"deny"}],
                  "contentDigest":format!("sha256:{}", "c".repeat(64))}],
        "skills":[{"vendor":"codex","name":"test","sourcePath":"skill/SKILL.md"}],
        "dependencies":["base",{
            "packageId":"another","registry":"main","branch":"test","kind":"node-addon",
            "addons":[{"name":"plugin","version":"1.0.0",
                       "capabilityGrant":{"read":{"allowed":true,"scope":"project"}},
                       "optional":false}]}],
        "loop":{"promotionReady":true,"usageContract":true,
                "requiredMockScenarios":["mock"],"expectedResults":["complete"],
                "requiredGates":["smoke"],"requiredPolicies":["policy"],"minimumEvidenceSchemaVersion":1},
        "environmentVariables":["MODE", {"name":"PUBLIC_MODE","description":"mode"}]
    }).as_object().unwrap().clone());
    let manifest = decode(&wire).unwrap();
    let metadata = manifest.canonical_metadata().unwrap();
    assert_eq!(metadata["kind"], "workflow");
    assert_eq!(metadata["minNokoVersion"], "0.1.0");
    assert_eq!(metadata["tags"], json!([]));
    assert_eq!(metadata["workflows"], wire["workflows"]);
    assert_eq!(metadata["plugins"], wire["addons"]);
    assert!(metadata.get("addons").is_none());
    assert_eq!(metadata["dependencies"][1]["kind"], "plugin");
    assert_eq!(
        metadata["dependencies"][1]["plugins"],
        wire["dependencies"][1]["addons"]
    );
    assert_eq!(metadata["skills"], wire["skills"]);
    assert_eq!(metadata["loop"], wire["loop"]);
    assert_eq!(metadata["environmentVariables"][0], "MODE");
    assert_eq!(metadata["environmentVariables"][1]["required"], true);
    assert_eq!(metadata["environmentVariables"][1]["secret"], false);
    assert!(metadata.get("integrity").is_none());
    assert_eq!(
        WorkflowManifest::decode(&manifest.encode_noko().unwrap(), ManifestSource::Noko).unwrap(),
        manifest
    );
}

#[test]
fn package_and_workflow_tags_distinguish_absence_from_malformed_values() {
    for source in [ManifestSource::Noko, ManifestSource::Riela] {
        let mut manifest = match source {
            ManifestSource::Noko => current(),
            ManifestSource::Riela => json!({"name": "legacy"}),
        };
        manifest["workflow"] = json!({"description": "default workflow"});
        manifest["workflows"] = json!(["flows/one", {"description": "another workflow"}]);
        let decode =
            |wire: &Value| WorkflowManifest::decode(&serde_json::to_vec(wire).unwrap(), source);
        for path in ["", "/workflow", "/workflows/1"] {
            let metadata = decode(&manifest).unwrap().canonical_metadata().unwrap();
            assert!(metadata.pointer(path).unwrap().get("tags").is_none());

            for tags in [Value::Null, json!("string"), json!(["tag", 7])] {
                let mut malformed = manifest.clone();
                malformed.pointer_mut(path).unwrap()["tags"] = tags.clone();
                assert!(
                    matches!(
                        decode(&malformed),
                        Err(ManifestError::Decode(DecodeError::Invalid(_)))
                    ),
                    "{source:?} {path}/tags: {tags}"
                );
            }
            for tags in [json!([]), json!(["tag"])] {
                let mut explicit = manifest.clone();
                explicit.pointer_mut(path).unwrap()["tags"] = tags.clone();
                let canonical = decode(&explicit).unwrap().canonical_metadata().unwrap();
                assert_eq!(canonical.pointer(path).unwrap()["tags"], tags);
            }
        }
    }
}

#[test]
fn current_manifest_emits_canonical_digest_text_before_decode() {
    const UPPERCASE: &str =
        "sha256:ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789";
    const LOWERCASE: &str =
        "sha256:abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789";
    let mut manifest = decode(&current()).unwrap();
    manifest.integrity.as_mut().unwrap().digest = UPPERCASE.into();

    let encoded = manifest.encode_noko().unwrap();
    let raw = std::str::from_utf8(&encoded).unwrap();
    assert!(raw.contains(&format!(r#""{LOWERCASE}""#)), "{raw}");
    let wire: Value = serde_json::from_slice(&encoded).unwrap();
    assert_eq!(wire["integrity"]["digest"], LOWERCASE);
    assert_eq!(wire["integrity"]["algorithm"], "sha256");
    assert_eq!(wire["integrity"]["format"], "noko-pkg-sha256-v1");
    assert_eq!(manifest.integrity.as_ref().unwrap().digest, UPPERCASE);

    manifest.integrity.as_mut().unwrap().digest = LOWERCASE.into();
    assert_eq!(
        WorkflowManifest::decode(&encoded, ManifestSource::Noko).unwrap(),
        manifest
    );
}

#[test]
fn malformed_and_duplicate_manifests_keep_typed_decode_errors() {
    let mut cases = vec![
        json!({}),
        json!({"name":"valid","version":"1.0.0"}),
        json!({"name":"valid","integrity":current()["integrity"]}),
        json!({"name":"../outside","version":"1.0.0","integrity":current()["integrity"]}),
    ];
    for key in ["algorithm", "format", "digest"] {
        let mut wire = current();
        wire["integrity"].as_object_mut().unwrap().remove(key);
        cases.push(wire);
    }
    let mut malformed = current();
    malformed["integrity"]["format"] = "new-format".into();
    cases.push(malformed);
    let mut malformed = current();
    malformed["integrity"]["digest"] = "sha256:short".into();
    cases.push(malformed);
    let mut malformed = current();
    malformed["workflowDirectory"] = "../escape".into();
    cases.push(malformed);
    for wire in cases {
        assert!(decode(&wire).is_err(), "{wire}");
    }
    let mut wire = current();
    wire["unexpected"] = true.into();
    assert!(matches!(
        decode(&wire),
        Err(ManifestError::Decode(DecodeError::UnsupportedKey { path, key }))
            if path == "/" && key == "unexpected"
    ));
    let mut wire = current();
    wire["dependencies"] = json!([{
        "packageId":"dependency",
        "plugins":[{"name":"plugin","version":"1","capabilityGrant":{"read":{"allowed":true,"extra":false}}}]
    }]);
    assert!(matches!(
        decode(&wire),
        Err(ManifestError::Decode(DecodeError::UnsupportedKey { path, key }))
            if path == "/dependencies/0/plugins/0/capabilityGrant/read" && key == "extra"
    ));
    let duplicate = br#"{"name":"first","name":"second"}"#;
    assert!(matches!(
        WorkflowManifest::decode(duplicate, ManifestSource::Riela),
        Err(ManifestError::Decode(DecodeError::Invalid(_)))
    ));

    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    assert!(read_root(&path).unwrap().is_none());
    fs::write(path.join("riela-package.json"), br#"{"name":"legacy"}"#).unwrap();
    assert_eq!(read_root(&path).unwrap().unwrap().0, ManifestSource::Riela);
    fs::write(path.join("noko-package.json"), b"malformed current file").unwrap();
    assert!(matches!(
        read_root(&path),
        Err(ManifestError::DuplicateManifest)
    ));
}

#[test]
fn legacy_native_bundles_are_metadata_only_and_legacy_md5_never_emits() {
    let raw = br#"{"name":"legacy","version":"1.0.0","kind":"node-addon","checksum":"900150983cd24fb0d6963f7d28e17f72","checksumAlgorithm":"md5","addons":[{"name":"example","version":"1","sourcePath":"bin/example.bundle","execution":{"kind":"native-bundle","abiVersion":1,"bundleIdentifier":"example.bundle","codeSignatureRequirement":"identifier example.bundle"}}]}"#;
    let parsed = WorkflowManifest::decode(raw, ManifestSource::Riela).unwrap();
    assert_eq!(parsed.kind, PackageKind::Plugin);
    assert!(parsed.verify_legacy_payload(ManifestSource::Riela, b"abc"));
    assert!(!parsed.verify_legacy_payload(ManifestSource::Riela, b"abd"));
    assert!(!parsed.verify_legacy_payload(ManifestSource::Noko, b"abc"));
    assert!(parsed.encode_noko().is_err());
    let inspections = parsed.native_bundle_inspections();
    assert_eq!(inspections.len(), 1);
    assert_eq!(inspections[0].cache_status, "unsupported_legacy_dlopen");
    assert_eq!(
        inspections[0].source_path.as_deref(),
        Some("bin/example.bundle")
    );
    assert_eq!(inspections[0].abi_version, Some(1));
    assert!(matches!(
        parsed.require_execution_supported(),
        Err(ManifestError::UnsupportedNativeBundle)
    ));

    let scratch = tempfile::tempdir().unwrap();
    let path = scratch.path().canonicalize().unwrap();
    fs::write(path.join("riela-package.json"), raw).unwrap();
    let inspected = inspect_package(&path).unwrap();
    assert!(matches!(
        inspected.registry_view(None),
        Err(ManifestError::UnsupportedNativeBundle)
    ));
    assert_eq!(fs::read(path.join("riela-package.json")).unwrap(), raw);

    let legacy = WorkflowManifest::decode(
        &serde_json::to_vec(&json!({
            "name":"legacy",
            "integrity":{"digestAlgorithm":"sha256","digest":format!("sha256:{}", "a".repeat(64))}
        }))
        .unwrap(),
        ManifestSource::Riela,
    )
    .unwrap();
    assert_eq!(
        legacy.integrity.unwrap().format.as_deref(),
        Some(INTEGRITY_FORMAT)
    );
}

#[test]
fn plugin_toml_rejects_unsafe_values_duplicate_keys_and_nested_unknowns() {
    const VALID: &str = r#"
id = "fixture"
name = "Fixture"
version = "1.2.3-rc.1+test"
min_noko_version = "0.1.0"
platforms = ["darwin-arm64", "linux-x64"]
[[build]]
command = "cargo"
args = ["build"]
timeout_seconds = 42
[[actions]]
name = "run"
executable = "bin/run"
workflow_ids = ["noko/example","riela/example"]
host_scopes = ["read","events:emit:example"]
sandbox = "auto"
[[events]]
name = "done"
on = ["session.completed"]
executable = "bin/done"
[[startup]]
name = "serve"
executable = "bin/serve"
restart_policy = "on-failure"
"#;
    let decoded = PluginManifest::decode(VALID).unwrap();
    let bindings = decoded.action_bindings().unwrap();
    assert_eq!(bindings[0].plugin_id, "fixture");
    assert_eq!(
        bindings[0].pinned_executable,
        std::path::Path::new("bin/run")
    );
    assert_eq!(bindings[0].workflow_ids, ["noko/example", "riela/example"]);
    assert_eq!(bindings[0].host_scopes, ["read", "events:emit:example"]);
    assert_eq!(
        decoded.canonical_metadata().unwrap()["startup"][0]["restart_policy"],
        "on-failure"
    );

    assert!(matches!(
        PluginManifest::decode(&VALID.replace("sandbox =", "unsupported =")),
        Err(DecodeError::UnsupportedKey { path, key })
            if path == "/actions/0" && key == "unsupported"
    ));
    for edited in [
        VALID.replace("sandbox = \"auto\"", "sandbox = \"none\""),
        VALID.replace("bin/run", "../run"),
        VALID.replace("bin/run", "C:/run"),
        VALID.replace("noko/example", "noko/apple-test"),
        VALID.replace("riela/example", "noko/example"),
        VALID.replace("linux-x64", "unsupported-platform"),
        VALID.replace("1.2.3-rc.1+test", "1.2.03"),
        VALID.replace("0.1.0", "0.1.0-001"),
        VALID.replace("name = \"run\"", "name = \"run\"\nname = \"again\""),
    ] {
        assert!(PluginManifest::decode(&edited).is_err(), "{edited}");
    }
}
