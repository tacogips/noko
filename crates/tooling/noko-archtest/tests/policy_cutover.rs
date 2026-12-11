use std::{fs, path::Path};

use noko_archtest::{PolicyAllowlist, RuleId, check_cutover_policy};
use tempfile::TempDir;

fn write(root: &Path, path: &str, text: &str) {
    let path = root.join(path);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, text).unwrap();
}

fn fixture(extra_package: bool, missing_expected: bool) -> TempDir {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let mut packages = vec!["noko-fsafe", "noko-flock", "noko-procrun"];
    if missing_expected {
        packages.pop();
    }
    if extra_package {
        packages.push("extra-deny");
    }
    let members = packages
        .iter()
        .map(|name| format!("'{name}'"))
        .collect::<Vec<_>>()
        .join(", ");
    write(
        root,
        "Cargo.toml",
        &format!("[workspace]\nresolver = '2'\nmembers = [{members}]\n"),
    );
    for name in packages {
        write(
            root,
            &format!("{name}/Cargo.toml"),
            &format!(
                "[package]\nname = '{name}'\nversion = '0.1.0'\nedition = '2021'\n[lints.rust]\nunsafe_code = 'deny'\n"
            ),
        );
        write(root, &format!("{name}/src/lib.rs"), "");
    }
    write(
        root,
        "testdata/audit/policy-allowlist.toml",
        "[unsafe]\nexpected = ['noko-fsafe', 'noko-flock', 'noko-procrun']\nabsent = ['noko-plugin-apple', 'noko-desktop']\nreason = 'D26'\n",
    );
    dir
}

fn check(root: &Path) -> Vec<noko_archtest::ArchViolation> {
    let allow = PolicyAllowlist::load(root).unwrap();
    check_cutover_policy(root, &allow).unwrap()
}

#[test]
fn clean_fixture_has_no_violations() {
    let dir = fixture(false, false);
    let violations = check(dir.path());
    assert!(violations.is_empty(), "{violations:#?}");
}

#[test]
fn live_workspace_has_no_cutover_policy_violations() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .unwrap();
    let violations = check(root);
    assert!(violations.is_empty(), "{violations:#?}");
}

#[test]
fn wording_scan_covers_user_facing_files_recursively() {
    let dir = fixture(false, false);
    let root = dir.path();
    for (path, text) in [
        ("docs/guide.md", "A Gateway is here"),
        (
            "testdata/contracts/graphql-api.sdl",
            "\"\"\"Gateways connect services.\"\"\"\ntype Query { x: String }",
        ),
        (
            "crates/plugins/vendor/nested/noko-plugin.toml",
            "description = 'gateway'",
        ),
        ("packaging/homebrew/units.toml", "description = 'gateway'"),
    ] {
        write(root, path, text);
    }
    let violations = check(root);
    for path in [
        "docs/guide.md",
        "testdata/contracts/graphql-api.sdl",
        "crates/plugins/vendor/nested/noko-plugin.toml",
        "packaging/homebrew/units.toml",
    ] {
        assert!(
            violations
                .iter()
                .any(|v| v.rule == RuleId::CutoverWording && v.path == Path::new(path)),
            "{path}: {violations:#?}"
        );
    }
}

#[test]
fn allowlisted_legacy_word_is_accepted() {
    let dir = fixture(false, false);
    let root = dir.path();
    write(root, "src/lib.rs", "const NAME: &str = \"kaiba\";\n");
    write(
        root,
        "testdata/audit/policy-allowlist.toml",
        "[[entries]]\npath = 'src/lib.rs'\nword = 'kaiba'\nreason = 'reject list'\ndecision = 'D26'\n\n[unsafe]\nexpected = ['noko-fsafe', 'noko-flock', 'noko-procrun']\nabsent = ['noko-plugin-apple', 'noko-desktop']\nreason = 'D26'\n",
    );
    let violations = check(root);
    assert!(violations.is_empty(), "{violations:#?}");
}

#[test]
fn apple_plugin_dir_is_rejected() {
    let dir = fixture(false, false);
    let path = "packaging/homebrew/units.toml";
    write(
        dir.path(),
        path,
        "[[units]]\nplugin_dir = 'plugins/apple-calendar'\n",
    );
    let violations = check(dir.path());
    assert!(
        violations
            .iter()
            .any(|v| v.rule == RuleId::AppleWorkflowPlugin && v.path == Path::new(path)),
        "{violations:#?}"
    );
}

#[test]
fn mismatched_unsafe_policy_is_rejected() {
    let dir = fixture(false, false);
    let path = "testdata/audit/policy-allowlist.toml";
    write(
        dir.path(),
        path,
        "[unsafe]\nexpected = ['noko-fsafe', 'noko-flock']\nabsent = ['noko-plugin-apple', 'noko-desktop']\nreason = 'D26'\n",
    );
    let violations = check(dir.path());
    assert!(
        violations
            .iter()
            .any(|v| v.rule == RuleId::UnsafeExactSet && v.path == Path::new(path)),
        "{violations:#?}"
    );
}

#[test]
fn ceiling_package_with_deny_is_rejected() {
    let dir = fixture(false, false);
    let root = dir.path();
    write(
        root,
        "Cargo.toml",
        "[workspace]\nresolver = '2'\nmembers = ['noko-fsafe', 'noko-flock', 'noko-procrun', 'noko-desktop']\n",
    );
    write(
        root,
        "noko-desktop/Cargo.toml",
        "[package]\nname = 'noko-desktop'\nversion = '0.1.0'\nedition = '2021'\n[lints.rust]\nunsafe_code = 'deny'\n",
    );
    write(root, "noko-desktop/src/lib.rs", "");
    let violations = check(root);
    assert!(
        violations
            .iter()
            .any(|v| v.rule == RuleId::UnsafeExactSet && v.message.contains("deny set mismatch")),
        "{violations:#?}"
    );
}

#[test]
fn production_legacy_name_and_stale_exception_are_rejected() {
    let dir = fixture(false, false);
    let root = dir.path();
    write(root, "src/lib.rs", "const NAME: &str = \"kaiba\";\n");
    write(
        root,
        "testdata/audit/policy-allowlist.toml",
        "[[entries]]\npath = 'src/missing.rs'\nword = 'monja'\nreason = 'compatibility'\ndecision = 'D26'\n\n[unsafe]\nexpected = ['noko-fsafe', 'noko-flock', 'noko-procrun']\nabsent = ['noko-plugin-apple', 'noko-desktop']\nreason = 'D26'\n",
    );
    let violations = check(root);
    assert!(
        violations
            .iter()
            .any(|v| v.rule == RuleId::LegacyNamespace && v.path == Path::new("src/lib.rs")),
        "{violations:#?}"
    );
    assert!(
        violations.iter().any(
            |v| v.rule == RuleId::LegacyNamespace && v.message.to_lowercase().contains("stale")
        ),
        "{violations:#?}"
    );
}

#[test]
fn apple_plugin_manifest_is_rejected() {
    let dir = fixture(false, false);
    write(
        dir.path(),
        "crates/plugins/apple/calendar/noko-plugin.toml",
        "name = 'calendar'\n",
    );
    let violations = check(dir.path());
    assert!(
        violations
            .iter()
            .any(|v| v.rule == RuleId::AppleWorkflowPlugin
                && v.path == Path::new("crates/plugins/apple/calendar/noko-plugin.toml")),
        "{violations:#?}"
    );
}

#[test]
fn unsafe_set_rejects_extra_and_missing_packages() {
    for (extra, missing) in [(true, false), (false, true)] {
        let dir = fixture(extra, missing);
        let violations = check(dir.path());
        assert!(
            violations.iter().any(|v| v.rule == RuleId::UnsafeExactSet),
            "extra={extra}, missing={missing}: {violations:#?}"
        );
    }
}
