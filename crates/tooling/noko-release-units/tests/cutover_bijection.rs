use noko_release_units::{reconcile_live_catalog, validate::ValidationError};
use std::{
    fs,
    path::{Path, PathBuf},
};

fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..")
}

// Copy only the inputs read by the reconciliation, leaving all mutations isolated.
fn fixture() -> tempfile::TempDir {
    let temp = tempfile::tempdir().unwrap();
    let source = root();
    for path in ["Cargo.toml", "packaging/homebrew/units.toml"] {
        let target = temp.path().join(path);
        fs::create_dir_all(target.parent().unwrap()).unwrap();
        fs::copy(source.join(path), target).unwrap();
    }
    for directory in ["bins", "crates/plugins"] {
        let source_dir = source.join(directory);
        let target_dir = temp.path().join(directory);
        fs::create_dir_all(&target_dir).unwrap();
        for entry in fs::read_dir(source_dir).unwrap() {
            let entry = entry.unwrap();
            if !entry.file_type().unwrap().is_dir() {
                continue;
            }
            let target = target_dir.join(entry.file_name());
            fs::create_dir_all(&target).unwrap();
            let manifest = entry.path().join("noko-plugin.toml");
            if manifest.is_file() {
                fs::copy(manifest, target.join("noko-plugin.toml")).unwrap();
            }
        }
    }
    temp
}

fn assert_error(root: &Path, expected: &str) {
    let errors: Vec<ValidationError> = reconcile_live_catalog(root).unwrap_err();
    assert!(
        errors.iter().any(|e| e.0.contains(expected)),
        "expected {expected:?}, got {errors:?}"
    );
}

fn replace_units(root: &Path, from: &str, to: &str) {
    let path = root.join("packaging/homebrew/units.toml");
    let text = fs::read_to_string(&path).unwrap();
    assert!(text.contains(from), "fixture input missing {from}");
    fs::write(path, text.replacen(from, to, 1)).unwrap();
}

#[test]
fn live_catalog_has_expected_counts() {
    let counts = reconcile_live_catalog(&root()).unwrap();
    assert_eq!(
        (
            counts.units,
            counts.binaries,
            counts.formulas,
            counts.casks,
            counts.bins_dirs,
            counts.plugin_manifests
        ),
        (25, 61, 60, 1, 60, 21)
    );
}

#[test]
fn absent_exempt_binary_directory_is_allowed() {
    let temp = fixture();
    fs::remove_dir(temp.path().join("bins/noko-app")).unwrap();
    let counts = reconcile_live_catalog(temp.path()).unwrap();
    assert_eq!(counts.bins_dirs, 59);
}

#[test]
fn extra_bins_directory_is_reported() {
    let temp = fixture();
    fs::create_dir(temp.path().join("bins/unmapped-binary")).unwrap();
    assert_error(
        temp.path(),
        "bins dir not in exactly one unit: unmapped-binary",
    );
}

#[test]
fn removed_bins_directory_is_reported() {
    let temp = fixture();
    fs::remove_dir_all(temp.path().join("bins/noko-ai-agents")).unwrap();
    assert_error(temp.path(), "missing binary source noko-ai-agents");
}

#[test]
fn manifest_without_unit_is_reported() {
    let temp = fixture();
    let plugin = temp.path().join("crates/plugins/unmapped-plugin");
    fs::create_dir(&plugin).unwrap();
    fs::write(plugin.join("noko-plugin.toml"), "id = 'unmapped-plugin'\n").unwrap();
    assert_error(
        temp.path(),
        "plugin manifest not owned by exactly one unit: unmapped-plugin",
    );
}

#[test]
fn duplicated_binary_is_reported() {
    let temp = fixture();
    replace_units(
        temp.path(),
        "binaries = [\"noko-ai-agents\"]",
        "binaries = [\"noko-ai-agents\", \"noko\"]",
    );
    assert_error(temp.path(), "binary declared by 2 units: noko");
}

#[test]
fn apple_manifest_is_reported() {
    let temp = fixture();
    let plugin = temp.path().join("crates/plugins/apple");
    fs::create_dir_all(&plugin).unwrap();
    fs::write(plugin.join("noko-plugin.toml"), "id = 'apple'\n").unwrap();
    assert_error(temp.path(), "Apple plugin directory forbidden");
}

#[test]
fn gateway_in_rendered_description_is_reported() {
    let temp = fixture();
    replace_units(
        temp.path(),
        "Workflow orchestration and plugin runtime CLI",
        "Workflow gateway CLI",
    );
    assert_error(temp.path(), "gateway in rendered formula");
}

#[test]
fn apple_variant_manifest_is_reported() {
    let temp = fixture();
    let plugin = temp.path().join("crates/plugins/apple-notes");
    fs::create_dir(&plugin).unwrap();
    fs::write(plugin.join("noko-plugin.toml"), "id = 'apple-notes'\n").unwrap();
    assert_error(temp.path(), "Apple plugin directory forbidden: apple-notes");
}
