#[allow(dead_code)]
mod common;
use std::path::Path;
fn copy_tree(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for item in std::fs::read_dir(from).unwrap() {
        let item = item.unwrap();
        let dest = to.join(item.file_name());
        if item.file_type().unwrap().is_dir() {
            copy_tree(&item.path(), &dest);
        } else {
            std::fs::copy(item.path(), dest).unwrap();
        }
    }
}
#[test]
fn manifest_is_current() {
    noko_formal_harness::manifest::verify_manifest(&common::workspace()).unwrap();
}
#[test]
fn mutation_is_detected() {
    let temp = tempfile::tempdir().unwrap();
    let root = common::workspace();
    copy_tree(
        &root.join("formal/NokoSpec"),
        &temp.path().join("formal/NokoSpec"),
    );
    copy_tree(
        &root.join("formal/Oracle"),
        &temp.path().join("formal/Oracle"),
    );
    copy_tree(
        &root.join("testdata/formal"),
        &temp.path().join("testdata/formal"),
    );
    let harness = "crates/tooling/noko-formal-harness/src";
    copy_tree(&root.join(harness), &temp.path().join(harness));
    for path in [
        "formal/NokoSpec.lean",
        "formal/Oracle.lean",
        "formal/lakefile.toml",
        "formal/lake-manifest.json",
    ] {
        std::fs::copy(root.join(path), temp.path().join(path)).unwrap();
    }
    noko_formal_harness::manifest::verify_manifest(temp.path()).unwrap();
    for (path, content) in [
        ("formal/NokoSpec.lean", "mutated"),
        ("testdata/formal/Common.GoogleTokenSource.jsonl", "tampered"),
        ("testdata/formal/Unknown.Module.jsonl", "unknown"),
        (
            "crates/tooling/noko-formal-harness/src/gen/common/google_token_source.rs",
            "modified",
        ),
        ("formal/NokoSpec/Extra.lean", "extra"),
    ] {
        let target = temp.path().join(path);
        let original = std::fs::read(&target).ok();
        std::fs::write(&target, content).unwrap();
        assert!(
            noko_formal_harness::manifest::verify_manifest(temp.path()).is_err(),
            "mutation was not detected: {path}"
        );
        if let Some(bytes) = original {
            std::fs::write(&target, bytes).unwrap();
        } else {
            std::fs::remove_file(&target).unwrap();
        }
    }
    let deleted = temp
        .path()
        .join("formal/Oracle/Groups/Common/Registry.lean");
    let contents = std::fs::read(&deleted).unwrap();
    std::fs::remove_file(&deleted).unwrap();
    assert!(noko_formal_harness::manifest::verify_manifest(temp.path()).is_err());
    std::fs::write(deleted, contents).unwrap();
}

#[test]
fn nested_module_inputs_use_full_spec_path_and_leaf_names() {
    let root = common::workspace();
    for (module, spec, generator, oracle) in [
        (
            "Plugins.Google.GoogleOAuthScope",
            "formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean",
            "crates/tooling/noko-formal-harness/src/gen/plugins_gp/google_o_auth_scope.rs",
            "formal/Oracle/Groups/PluginsGP/GoogleOAuthScope.lean",
        ),
        (
            "Plugins.SocialWebApple.PdfPolicy",
            "formal/NokoSpec/Plugins/SocialWebApple/PdfPolicy.lean",
            "crates/tooling/noko-formal-harness/src/gen/plugins_swa/pdf_policy.rs",
            "formal/Oracle/Groups/PluginsSWA/PdfPolicy.lean",
        ),
        (
            "Plugins.SocialWebApple.S3AnydocPolicy",
            "formal/NokoSpec/Plugins/SocialWebApple/S3AnydocPolicy.lean",
            "crates/tooling/noko-formal-harness/src/gen/plugins_swa/s3_anydoc_policy.rs",
            "formal/Oracle/Groups/PluginsSWA/S3AnydocPolicy.lean",
        ),
    ] {
        let inputs = noko_formal_harness::manifest::module_inputs(&root, module).unwrap();
        for expected in [spec, generator, oracle] {
            assert!(
                inputs.contains_key(expected),
                "{module}: missing {expected}"
            );
        }
    }
}
