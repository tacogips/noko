#![cfg(unix)]

use noko_fsafe::Root;
use noko_pkg::{
    integrity::{
        IntegrityError, Metadata, PackageFile, digest, digest_tree, frame, inspect_package,
        inspect_pinned_package,
    },
    manifest::{INTEGRITY_FORMAT, PackageManifests},
};
use noko_registry::{IntegrityStatus, PackageKind, PackageManifestView};
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::{
        fs::{PermissionsExt, symlink},
        net::UnixListener,
    },
    path::Path,
};

const WORKFLOW_BYTES: &[u8] = br#"{"id":"example","nodes":[]}"#;
const ACTION_BYTES: &[u8] = b"#!/bin/sh\nexit 0\n";
const PLUGIN: &str = r#"
id = "fixture"
name = "Fixture"
version = "1.0.0"
[[actions]]
name = "run"
executable = "bin/run"
workflow_ids = ["noko/example"]
host_scopes = ["read"]
"#;

fn content(path: &str, executable: bool, bytes: &[u8]) -> PackageFile {
    PackageFile {
        path: path.into(),
        executable,
        content: bytes.into(),
    }
}

fn fixture_metadata() -> Metadata {
    Metadata::Workflow(json!({"name":"fixture","kind":"workflow","version":"1.0.0"}))
}

fn write_current(path: &Path, trusted: &str, selection: Value) {
    fs::write(
        path.join("noko-package.json"),
        serde_json::to_vec(&json!({
            "name":"fixture", "version":"1.0.0", "workflowDirectory":"flows",
            "workflows":selection,
            "integrity":{"algorithm":"sha256","format":INTEGRITY_FORMAT,"digest":trusted}
        }))
        .unwrap(),
    )
    .unwrap();
}

fn stamp() -> String {
    format!("sha256:{}", "0".repeat(64))
}

#[test]
fn v1_three_shapes_match_independent_exact_frames_and_hashes() {
    const META_WORKFLOW: &str = r#"{"packageShape":"workflow","workflowManifest":{"kind":"workflow","name":"example","version":"1.0.0","workflow":"workflow.json"}}"#;
    const META_PLUGIN: &str = r#"{"packageShape":"plugin","pluginManifest":{"actions":[{"executable":"bin/run","host_scopes":[],"name":"run","workflow_ids":["example"]}],"id":"noko/example","name":"example","version":"1.0.0"}}"#;
    const META_COMBINED: &str = r#"{"packageShape":"combined","pluginManifest":{"actions":[{"executable":"bin/run","host_scopes":[],"name":"run","workflow_ids":["example"]}],"id":"noko/example","name":"example","version":"1.0.0"},"workflowManifest":{"kind":"workflow","name":"example","version":"1.0.0","workflow":"workflow.json"}}"#;
    const WF_FRAME: &[u8] = b"file\0\0\0\0\0\0\0\0\x0dworkflow.json\0\0\0\0\0\0\0\0\x1b{\"id\":\"example\",\"nodes\":[]}";
    const ACTION_FRAME: &[u8] =
        b"file\0\0\0\0\0\0\0\0\x07bin/run\x01\0\0\0\0\0\0\0\x11#!/bin/sh\nexit 0\n";
    let workflow: Value =
        serde_json::from_str::<Value>(META_WORKFLOW).unwrap()["workflowManifest"].clone();
    let plugin: Value =
        serde_json::from_str::<Value>(META_PLUGIN).unwrap()["pluginManifest"].clone();
    let script = content("bin/run", true, ACTION_BYTES);
    let definition = content("workflow.json", false, WORKFLOW_BYTES);
    for (metadata, files, expected_meta, expected_files, hash) in [
        (
            Metadata::Workflow(workflow.clone()),
            vec![definition.clone()],
            META_WORKFLOW,
            WF_FRAME.to_vec(),
            "sha256:b11302e5052dac5fdd0028afc7c31ce119c9fa13652a37e28db8c08c367f346c",
        ),
        (
            Metadata::Plugin(plugin.clone()),
            vec![script.clone()],
            META_PLUGIN,
            ACTION_FRAME.to_vec(),
            "sha256:e19b9018d7af1f2fa8088f019f1280a13c5b954cd2a3efc64c4f682c4eddb5ff",
        ),
        (
            Metadata::Combined { workflow, plugin },
            vec![definition, script],
            META_COMBINED,
            [ACTION_FRAME, WF_FRAME].concat(),
            "sha256:43007de34499aec9437cd810db71a677994287555dd3bf464b05cd47b0ec7c5f",
        ),
    ] {
        let expected = [
            b"noko-pkg-sha256-v1\0meta\0".as_slice(),
            &(expected_meta.len() as u64).to_be_bytes(),
            expected_meta.as_bytes(),
            b"files\0",
            &(files.len() as u64).to_be_bytes(),
            &expected_files,
        ]
        .concat();
        assert_eq!(frame(&metadata, &files).unwrap(), expected);
        assert_eq!(digest(&metadata, &files).unwrap(), hash);
    }
}

#[test]
fn typed_package_shapes_match_frozen_canonical_metadata_frames_and_live_hashes() {
    const WORKFLOW_WIRE: &str = r#"{
        "workflowDirectory": "flows",
        "version": "1.0.0",
        "name": "fixture",
        "integrity": {
            "digest": "sha256:0000000000000000000000000000000000000000000000000000000000000000",
            "format": "noko-pkg-sha256-v1",
            "algorithm": "sha256"
        }
    }"#;
    const PLUGIN_WIRE: &str = r#"
name = "Fixture"
version = "1.0.0"
platforms = ["darwin-arm64"]
min_noko_version = "0.1.0"
id = "fixture"

[[actions]]
name = "list"
executable = "bin/list"
workflow_ids = ["noko/fixture-list"]
host_scopes = ["read"]
args = ["--mode", "info"]
"#;
    // Frozen independently generated vectors from independent-vectors/package-integrity.json.
    const WORKFLOW_BODY: &str = r#""workflowManifest":{"kind":"workflow","name":"fixture","version":"1.0.0","workflowDirectory":"flows"}"#;
    const PLUGIN_BODY: &str = concat!(
        r#""pluginManifest":{"actions":[{"args":["--mode","info"],"executable":"bin/list","host_scopes":["read"],"name":"list","workflow_ids":["noko/fixture-list"]}],"#,
        r#""id":"fixture","min_noko_version":"0.1.0","name":"Fixture","platforms":["darwin-arm64"],"version":"1.0.0"}"#,
    );
    const FRAME_PREFIX: &[u8] = b"noko-pkg-sha256-v1\0meta\0";
    const FILES_HEADER: &[u8] = b"files\0\0\0\0\0\0\0\0\x03";
    const LIST_FRAME: &[u8] = b"file\0\0\0\0\0\0\0\0\x08bin/list\x01\0\0\0\0\0\0\0\x08fixture\n";
    const CAFE_FRAME: &[u8] = b"file\0\0\0\0\0\0\0\0\x09caf\xc3\xa9.txt\0\0\0\0\0\0\0\0\x06hello\n";
    const EMPTY_FRAME: &[u8] = b"file\0\0\0\0\0\0\0\0\x05empty\0\0\0\0\0\0\0\0\0";

    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let files = [
        content("caf\u{e9}.txt", false, b"hello\n"),
        content("bin/list", true, b"fixture\n"),
        content("empty", false, b""),
    ];
    for (shape, workflow_body, plugin_body, meta_size, expected_digest) in [
        (
            "workflow",
            Some(WORKFLOW_BODY),
            None,
            [0, 0, 0, 0, 0, 0, 0, 0x81],
            "sha256:49a7cf87893d3073faee8168e724f52cce3e96084ab2ac806eb736a8e32f79a2",
        ),
        (
            "plugin",
            None,
            Some(PLUGIN_BODY),
            [0, 0, 0, 0, 0, 0, 1, 0x1f],
            "sha256:e97acd4565348fcee7a81680d16900e349323bc0ab9eaa4dfcf9c9d6c9ea90de",
        ),
        (
            "combined",
            Some(WORKFLOW_BODY),
            Some(PLUGIN_BODY),
            [0, 0, 0, 0, 0, 0, 1, 0x87],
            "sha256:4b44bcf06731d78978f253261567d2d059062c6ed35b438f7dbc9015251fa2ca",
        ),
    ] {
        let tree = base.join(shape);
        fs::create_dir_all(tree.join("bin")).unwrap();
        if workflow_body.is_some() {
            fs::write(tree.join("noko-package.json"), WORKFLOW_WIRE).unwrap();
        }
        if plugin_body.is_some() {
            fs::write(tree.join("noko-plugin.toml"), PLUGIN_WIRE).unwrap();
        }
        for file in &files {
            let path = tree.join(&file.path);
            fs::write(&path, &file.content).unwrap();
            let mode = if file.executable { 0o755 } else { 0o644 };
            fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
        }

        let pinned = Root::open(&tree, true, None).unwrap();
        let decoded = PackageManifests::read_pinned(&pinned).unwrap();
        let metadata = Metadata::from_manifests(&decoded).unwrap();
        let actual = frame(&metadata, &files).unwrap();
        let mut expected_metadata = format!(r#"{{"packageShape":"{shape}""#);
        for section in [plugin_body, workflow_body].into_iter().flatten() {
            expected_metadata.push(',');
            expected_metadata.push_str(section);
        }
        expected_metadata.push('}');
        let expected_metadata = expected_metadata.as_bytes();
        let meta_start = FRAME_PREFIX.len() + meta_size.len();
        assert_eq!(
            &actual[meta_start..meta_start + expected_metadata.len()],
            expected_metadata,
            "canonical metadata for {shape}"
        );
        let expected_frame = [
            FRAME_PREFIX,
            &meta_size,
            expected_metadata,
            FILES_HEADER,
            LIST_FRAME,
            CAFE_FRAME,
            EMPTY_FRAME,
        ]
        .concat();
        assert_eq!(actual, expected_frame, "canonical frame for {shape}");
        // The independent inventory contains no workflow.json, so use the
        // digest entry point that accepts metadata already read from the tree.
        assert_eq!(
            digest_tree(&tree, &metadata).unwrap(),
            expected_digest,
            "{shape}"
        );
    }
}

#[test]
fn v1_distinguishes_legacy_unframed_collisions_and_detects_nfc_aliases() {
    let metadata = fixture_metadata();
    let one = [content("a", false, b"alpha\npath:b\nbeta")];
    let two = [content("a", false, b"alpha"), content("b", false, b"beta")];
    assert_ne!(
        digest(&metadata, &one).unwrap(),
        digest(&metadata, &two).unwrap()
    );

    let nfc = content("caf\u{e9}.txt", false, b"same");
    let nfd = content("cafe\u{301}.txt", false, b"same");
    assert_eq!(
        digest(&metadata, std::slice::from_ref(&nfc)).unwrap(),
        digest(&metadata, std::slice::from_ref(&nfd)).unwrap()
    );
    assert!(matches!(
        digest(&metadata, &[nfc, nfd]),
        Err(IntegrityError::DuplicateNormalizedPath { normalized, first_raw, second_raw })
            if normalized == "caf\u{e9}.txt" && first_raw == "caf\u{e9}.txt" && second_raw == "cafe\u{301}.txt"
    ));

    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let left = base.join("left");
    let right = base.join("right");
    fs::create_dir(&left).unwrap();
    fs::create_dir(&right).unwrap();
    fs::write(left.join("caf\u{e9}.txt"), b"same").unwrap();
    fs::write(right.join("cafe\u{301}.txt"), b"same").unwrap();
    assert_eq!(
        digest_tree(&left, &metadata).unwrap(),
        digest_tree(&right, &metadata).unwrap()
    );

    fs::write(left.join("cafe\u{301}.txt"), b"changed").unwrap();
    let names = Root::open(&left, true, None).unwrap().names_at("").unwrap();
    if names.len() == 2 {
        assert!(matches!(
            digest_tree(&left, &metadata),
            Err(IntegrityError::DuplicateNormalizedPath { .. })
        ));
    }
}

#[test]
fn read_only_pinned_inspection_binds_manifest_selection_and_trusted_registry_state() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let root = base.join("package");
    for path in ["flows/one", "flows/two", "bin", ".git", "nested/__MACOSX"] {
        fs::create_dir_all(root.join(path)).unwrap();
    }
    fs::write(root.join("flows/one/workflow.json"), WORKFLOW_BYTES).unwrap();
    fs::write(
        root.join("flows/two/workflow.json"),
        br#"{"id":"second","nodes":[]}"#,
    )
    .unwrap();
    fs::write(root.join("bin/run"), ACTION_BYTES).unwrap();
    fs::set_permissions(root.join("bin/run"), fs::Permissions::from_mode(0o755)).unwrap();
    fs::write(root.join(".git/ignored"), b"ignored").unwrap();
    fs::write(root.join("nested/__MACOSX/ignored"), b"ignored").unwrap();
    fs::write(root.join("noko-plugin.toml"), PLUGIN).unwrap();
    let selected = json!(["one/workflow.json", "two"]);
    write_current(&root, &stamp(), selected.clone());
    let draft = inspect_package(&root).unwrap();
    assert_eq!(draft.declared_checksum_matches(), Some(false));
    let expected = draft.digest().to_owned();
    write_current(&root, &expected, selected.clone());

    fs::set_permissions(&root, fs::Permissions::from_mode(0o555)).unwrap();
    let pinned = Root::open(&root, true, None).unwrap();
    let before = pinned.inventory().unwrap();
    let inspected = inspect_pinned_package(&pinned).unwrap();
    assert_eq!(pinned.inventory().unwrap(), before);
    fs::set_permissions(&root, fs::Permissions::from_mode(0o755)).unwrap();

    assert_eq!(inspected.digest(), expected);
    assert_eq!(inspected.declared_checksum_matches(), Some(true));
    let unverified = inspected.registry_view(None).unwrap();
    assert_eq!(unverified.integrity, IntegrityStatus::Unverified);
    let verified = inspected.registry_view(Some(&expected)).unwrap();
    assert_eq!(verified.kind, PackageKind::Combined);
    assert_eq!(verified.integrity, IntegrityStatus::Verified);
    assert_eq!(
        verified
            .workflows
            .iter()
            .map(|workflow| (workflow.id.as_str(), workflow.path.as_path()))
            .collect::<Vec<_>>(),
        [
            ("example", Path::new("flows/one")),
            ("second", Path::new("flows/two"))
        ]
    );
    assert_eq!(
        verified.plugin_actions[0].pinned_executable,
        Path::new("bin/run")
    );
    assert_eq!(verified.plugin_actions[0].host_scopes, ["read"]);

    let different_trusted_digest = stamp();
    assert_ne!(inspected.digest(), different_trusted_digest);
    let mismatch = PackageManifestView {
        integrity: IntegrityStatus::Mismatch,
        ..verified.clone()
    };
    assert_eq!(
        inspected
            .registry_view(Some(&different_trusted_digest))
            .unwrap(),
        mismatch,
        "the declaration matches, but the independent digest differs"
    );
    assert_eq!(
        draft.registry_view(Some(draft.digest())).unwrap(),
        mismatch,
        "the independent digest matches, but the declaration is stale"
    );
    assert_eq!(
        unverified,
        PackageManifestView {
            integrity: IntegrityStatus::Unverified,
            ..verified.clone()
        }
    );

    for (before, after) in [
        ("bin/run", "bin/other"),
        ("noko/example", "noko/another"),
        ("\"read\"", "\"write\""),
    ] {
        fs::write(root.join("noko-plugin.toml"), PLUGIN.replace(before, after)).unwrap();
        let changed = inspect_package(&root).unwrap();
        assert_ne!(changed.digest(), expected);
        let mismatch = changed.registry_view(Some(&expected)).unwrap();
        assert_eq!(mismatch.integrity, IntegrityStatus::Mismatch);
        assert_eq!(mismatch.name, verified.name);
        assert_eq!(mismatch.workflows, verified.workflows);
    }
    fs::write(root.join("noko-plugin.toml"), PLUGIN).unwrap();
    write_current(&root, &expected, json!(["two"]));
    let changed = inspect_package(&root).unwrap();
    assert_ne!(changed.digest(), expected);
    assert_eq!(
        changed.registry_view(Some(&expected)).unwrap().workflows[0].id,
        "second"
    );
    write_current(&root, &expected, selected);
    fs::write(root.join(".git/ignored"), b"changed but ignored").unwrap();
    assert_eq!(inspect_package(&root).unwrap().digest(), expected);

    fs::remove_file(root.join("noko-plugin.toml")).unwrap();
    assert_eq!(
        inspect_package(&root)
            .unwrap()
            .registry_view(None)
            .unwrap()
            .kind,
        PackageKind::Workflow
    );
    fs::remove_file(root.join("noko-package.json")).unwrap();
    fs::write(root.join("noko-plugin.toml"), PLUGIN).unwrap();
    let plugin = inspect_package(&root).unwrap().registry_view(None).unwrap();
    assert_eq!(plugin.kind, PackageKind::Plugin);
    assert!(plugin.workflows.is_empty());
    assert_eq!(plugin.name, "fixture");
}

#[test]
fn raw_descriptor_stream_binds_owner_exec_and_all_chunks_and_rejects_links_and_sockets() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let package = base.join("package");
    fs::create_dir(&package).unwrap();
    let asset = package.join("asset");
    let mut bytes = vec![b'a'; 128 * 1024 + 19];
    fs::write(&asset, &bytes).unwrap();
    fs::set_permissions(&asset, fs::Permissions::from_mode(0o644)).unwrap();
    let metadata = fixture_metadata();
    let configuration = digest_tree(&package, &metadata).unwrap();
    assert_eq!(
        configuration,
        digest(&metadata, &[content("asset", false, &bytes)]).unwrap()
    );
    fs::set_permissions(&asset, fs::Permissions::from_mode(0o654)).unwrap();
    assert_eq!(digest_tree(&package, &metadata).unwrap(), configuration);
    fs::set_permissions(&asset, fs::Permissions::from_mode(0o754)).unwrap();
    let executable = digest_tree(&package, &metadata).unwrap();
    assert_ne!(executable, configuration);
    assert_eq!(
        executable,
        digest(&metadata, &[content("asset", true, &bytes)]).unwrap()
    );
    *bytes.last_mut().unwrap() = b'b';
    fs::write(&asset, &bytes).unwrap();
    assert_ne!(digest_tree(&package, &metadata).unwrap(), executable);

    symlink(&package, base.join("root-alias")).unwrap();
    assert!(matches!(
        digest_tree(&base.join("root-alias"), &metadata),
        Err(IntegrityError::UnsafeEntry(_))
    ));
    symlink(&asset, package.join("link")).unwrap();
    assert!(
        matches!(digest_tree(&package, &metadata), Err(IntegrityError::UnsafeEntry(path)) if path == "link")
    );
    fs::remove_file(package.join("link")).unwrap();
    let socket = package.join("socket");
    let _listener = UnixListener::bind(&socket).unwrap();
    assert!(
        matches!(digest_tree(&package, &metadata), Err(IntegrityError::UnsafeEntry(path)) if path == "socket")
    );
}

#[test]
fn legacy_manifest_checksum_is_evaluated_read_only_and_does_not_authorize_v1() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fs::write(root.join("a"), b"abc").unwrap();
    fs::write(root.join("riela-package.json"), br#"{"name":"legacy","version":"1.0.0","kind":"node-addon","checksum":"deee48d4f12e55c7d60997620f152659","checksumAlgorithm":"md5"}"#).unwrap();
    let inspection = inspect_package(&root).unwrap();
    assert_eq!(inspection.declared_checksum_matches(), Some(true));
    assert_eq!(
        inspection.registry_view(None).unwrap().integrity,
        IntegrityStatus::Unverified
    );
    fs::write(root.join("a"), b"changed").unwrap();
    assert_eq!(
        inspect_package(&root).unwrap().declared_checksum_matches(),
        Some(false)
    );
}

#[test]
fn explicit_typed_metadata_can_frame_before_new_manifest_emission() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fs::write(root.join("noko-plugin.toml"), PLUGIN).unwrap();
    let pinned = Root::open(&root, true, None).unwrap();
    let typed = PackageManifests::read_pinned(&pinned).unwrap();
    let raw = Metadata::from_manifests(&typed).unwrap();
    assert_eq!(
        digest_tree(&root, &raw).unwrap(),
        inspect_package(&root).unwrap().digest()
    );
}

#[test]
fn ignored_tree_payload_is_not_read_and_included_payload_is_bounded() {
    use noko_pkg::archive::{MAX_ENTRY_BYTES, MAX_EXPANDED_BYTES};

    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let metadata = Metadata::Workflow(json!({"name": "example"}));
    let expected = digest(&metadata, &[]).unwrap();
    fs::create_dir(root.join(".git")).unwrap();
    fs::File::create(root.join(".git/sparse"))
        .unwrap()
        .set_len(MAX_ENTRY_BYTES + 1)
        .unwrap();
    assert_eq!(digest_tree(&root, &metadata).unwrap(), expected);

    fs::rename(root.join(".git/sparse"), root.join("sparse")).unwrap();
    assert!(matches!(
        digest_tree(&root, &metadata),
        Err(IntegrityError::PayloadLimit)
    ));
    fs::remove_file(root.join("sparse")).unwrap();

    for index in 0..=MAX_EXPANDED_BYTES / MAX_ENTRY_BYTES {
        fs::File::create(root.join(format!("sparse-{index}")))
            .unwrap()
            .set_len(MAX_ENTRY_BYTES)
            .unwrap();
    }
    assert!(matches!(
        digest_tree(&root, &metadata),
        Err(IntegrityError::PayloadLimit)
    ));
}

#[test]
fn unsafe_entry_in_ignored_subtree_is_rejected_even_though_payload_is_ignored() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fs::create_dir(root.join(".git")).unwrap();
    symlink(root.join("absent"), root.join(".git/link")).unwrap();
    let metadata = Metadata::Workflow(json!({"name": "example"}));
    assert!(matches!(
        digest_tree(&root, &metadata),
        Err(IntegrityError::UnsafeEntry(path)) if path == ".git/link"
    ));
}

#[test]
fn workflow_view_preserves_the_pinned_directory_spelling() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fs::create_dir_all(root.join("flows/Actual")).unwrap();
    fs::write(root.join("flows/Actual/workflow.json"), WORKFLOW_BYTES).unwrap();
    let requested = if root.join("flows/actual").exists() {
        "actual"
    } else {
        "Actual"
    };
    write_current(&root, &stamp(), json!([requested]));
    let inspected = inspect_package(&root).unwrap();
    let view = inspected.registry_view(None).unwrap();
    assert_eq!(view.workflows[0].path, Path::new("flows/Actual"));
}

fn action_fixture(root: &Path, action: &str) {
    fs::write(
        root.join("noko-plugin.toml"),
        PLUGIN.replace("bin/run", action),
    )
    .unwrap();
}

fn assert_action_mismatch(root: &Path, trust: &str, declared_action: &str) {
    let inspection = inspect_package(root).unwrap();
    let unverified = inspection.registry_view(None).unwrap();
    assert_eq!(unverified.integrity, IntegrityStatus::Unverified);
    assert_eq!(
        unverified.plugin_actions[0].pinned_executable,
        Path::new(declared_action)
    );
    assert_eq!(
        inspection.registry_view(Some(trust)).unwrap(),
        PackageManifestView {
            integrity: IntegrityStatus::Mismatch,
            ..unverified
        }
    );
}

#[test]
fn action_digest_coverage_excludes_ignored_and_raw_manifest_payloads() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fs::create_dir(root.join(".git")).unwrap();
    fs::create_dir(root.join("bin")).unwrap();
    fs::write(root.join("bin/run"), b"inert payload").unwrap();
    fs::set_permissions(root.join("bin/run"), fs::Permissions::from_mode(0o755)).unwrap();
    fs::hard_link(root.join("bin/run"), root.join(".git/inert")).unwrap();

    action_fixture(&root, ".git/inert");
    let initial = inspect_package(&root).unwrap();
    assert!(!initial.action_payloads_covered());
    let original = initial.digest();
    assert_action_mismatch(&root, original, ".git/inert");
    fs::remove_file(root.join(".git/inert")).unwrap();
    fs::write(root.join(".git/inert"), b"other inert payload").unwrap();
    fs::set_permissions(root.join(".git/inert"), fs::Permissions::from_mode(0o755)).unwrap();
    assert_eq!(inspect_package(&root).unwrap().digest(), original);
    assert_action_mismatch(&root, original, ".git/inert");

    action_fixture(&root, ".GIT/inert");
    let alias_digest = inspect_package(&root).unwrap().digest().to_owned();
    assert_action_mismatch(&root, &alias_digest, ".GIT/inert");

    action_fixture(&root, "noko-plugin.toml");
    fs::set_permissions(
        root.join("noko-plugin.toml"),
        fs::Permissions::from_mode(0o755),
    )
    .unwrap();
    let manifest_digest = inspect_package(&root).unwrap().digest().to_owned();
    assert_action_mismatch(&root, &manifest_digest, "noko-plugin.toml");
}

#[test]
fn action_digest_coverage_requires_present_owner_executable_bytes() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fs::create_dir(root.join("bin")).unwrap();
    action_fixture(&root, "bin/run");
    let executable = root.join("bin/run");
    fs::write(&executable, b"first inert payload").unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o755)).unwrap();
    let initial = inspect_package(&root).unwrap();
    let expected = initial.digest();
    let verified = initial.registry_view(Some(expected)).unwrap();
    assert_eq!(verified.integrity, IntegrityStatus::Verified);
    assert_eq!(
        verified.plugin_actions[0].pinned_executable,
        Path::new("bin/run")
    );

    fs::write(&executable, b"other inert payload").unwrap();
    assert_action_mismatch(&root, expected, "bin/run");
    let changed = inspect_package(&root).unwrap();
    assert_eq!(
        changed
            .registry_view(Some(changed.digest()))
            .unwrap()
            .integrity,
        IntegrityStatus::Verified
    );
    assert_ne!(expected, changed.digest());

    fs::set_permissions(&executable, fs::Permissions::from_mode(0o655)).unwrap();
    let non_executable = inspect_package(&root).unwrap();
    assert!(!non_executable.action_payloads_covered());
    assert_ne!(non_executable.digest(), changed.digest());
    assert_action_mismatch(&root, changed.digest(), "bin/run");
    assert_action_mismatch(&root, non_executable.digest(), "bin/run");

    fs::remove_file(executable).unwrap();
    let missing = inspect_package(&root).unwrap();
    assert_action_mismatch(&root, expected, "bin/run");
    assert_action_mismatch(&root, missing.digest(), "bin/run");

    fs::create_dir(root.join("bin/run")).unwrap();
    let directory = inspect_package(&root).unwrap();
    assert_action_mismatch(&root, directory.digest(), "bin/run");
}

#[test]
fn action_digest_coverage_keeps_shipped_names_distinct_from_relative_files() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    action_fixture(&root, "noko-gmail-reader");
    let inspection = inspect_package(&root).unwrap();
    assert!(inspection.action_payloads_covered());
    let verified = inspection.registry_view(Some(inspection.digest())).unwrap();
    assert_eq!(verified.integrity, IntegrityStatus::Verified);
    assert_eq!(
        verified.plugin_actions[0].pinned_executable,
        Path::new("noko-gmail-reader")
    );

    action_fixture(&root, "bin/noko-gmail-reader");
    let local = inspect_package(&root).unwrap();
    assert_action_mismatch(&root, local.digest(), "bin/noko-gmail-reader");
}

#[test]
fn action_digest_coverage_checks_root_executables_and_filesystem_aliases() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let root_executable = root.join("Runner");
    fs::write(&root_executable, b"inert regular file").unwrap();
    fs::set_permissions(&root_executable, fs::Permissions::from_mode(0o755)).unwrap();

    action_fixture(&root, "Runner");
    let included = inspect_package(&root).unwrap();
    assert!(included.action_payloads_covered());
    let verified = included.registry_view(Some(included.digest())).unwrap();
    assert_eq!(verified.integrity, IntegrityStatus::Verified);
    assert_eq!(
        verified.plugin_actions[0].pinned_executable,
        Path::new("Runner")
    );

    action_fixture(&root, "runner");
    let alias = inspect_package(&root).unwrap();
    assert!(!alias.action_payloads_covered());
    assert_action_mismatch(&root, alias.digest(), "runner");

    let composed_name = "caf\u{e9}";
    let decomposed_name = "cafe\u{301}";
    let unicode_executable = root.join(composed_name);
    fs::write(&unicode_executable, b"included unicode executable").unwrap();
    fs::set_permissions(&unicode_executable, fs::Permissions::from_mode(0o755)).unwrap();
    action_fixture(&root, decomposed_name);
    let unicode = inspect_package(&root).unwrap();
    if root.join(decomposed_name).exists() {
        assert!(unicode.action_payloads_covered());
        let view = unicode.registry_view(Some(unicode.digest())).unwrap();
        assert_eq!(view.integrity, IntegrityStatus::Verified);
        assert_eq!(
            view.plugin_actions[0].pinned_executable,
            Path::new(decomposed_name)
        );
    } else {
        assert!(!unicode.action_payloads_covered());
        assert_action_mismatch(&root, unicode.digest(), decomposed_name);
    }
}

#[test]
fn inspection_identifies_a_derived_workflow_without_resolving_its_parent() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap().join("package");
    fs::create_dir_all(root.join("flows/derived")).unwrap();
    fs::write(
        root.join("flows/derived/workflow.json"),
        br#"{"workflowId":"derived","extends":{"workflowId":"base-elsewhere"}}"#,
    )
    .unwrap();
    write_current(&root, &stamp(), json!(["derived"]));
    let pinned = Root::open(&root, true, None).unwrap();
    let view = inspect_pinned_package(&pinned)
        .unwrap()
        .registry_view(None)
        .unwrap();
    assert_eq!(view.workflows.len(), 1);
    assert_eq!(view.workflows[0].id, "derived");
}
