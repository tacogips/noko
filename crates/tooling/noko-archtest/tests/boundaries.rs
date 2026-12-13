use noko_archtest::{
    ArchConfig, RuleId, check_workspace,
    metadata::{Package, WorkspaceGraph},
    rules, scan,
};
use std::{fs, path::Path};

fn package(name: &str, path: &str, deps: &[&str]) -> Package {
    Package {
        name: name.into(),
        path: path.into(),
        dependencies: deps.iter().map(|s| (*s).into()).collect(),
    }
}
fn write(root: &Path, path: &str, content: &str) {
    let path = root.join(path);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, content).unwrap();
}
fn has(v: &[noko_archtest::ArchViolation], rule: RuleId) -> bool {
    v.iter().any(|v| v.rule == rule)
}

#[test]
fn live_workspace() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .unwrap();
    let violations = check_workspace(root).unwrap();
    assert!(violations.is_empty(), "{violations:#?}");
}

#[test]
fn graph_rules() {
    let graph = WorkspaceGraph::new(vec![
        package(
            "foundation",
            "crates/foundation/foundation",
            &["core", "other"],
        ),
        package("other", "crates/foundation/other", &[]),
        package("core", "crates/core/core", &[]),
        package("noko-x-reader", "bins/noko-x-reader", &["middle"]),
        package(
            "middle",
            "crates/plugins/middle",
            &["noko-x-writer", "core"],
        ),
        package("noko-x-writer", "crates/plugins/writer", &[]),
        package("service", "crates/services/service", &["middle"]),
    ]);
    let v = rules::check_graph(&graph);
    assert!(has(&v, RuleId::FoundationDeps));
    assert!(has(&v, RuleId::TierIsolation));
    let foundation: Vec<_> = v
        .iter()
        .filter(|x| x.rule == RuleId::FoundationDeps)
        .collect();
    assert_eq!(foundation.len(), 2);
    for dep in ["core", "other"] {
        assert!(
            foundation
                .iter()
                .any(|x| x.message.contains("foundation") && x.message.contains(dep))
        );
    }
    let tier: Vec<_> = v
        .iter()
        .filter(|x| x.rule == RuleId::TierIsolation)
        .collect();
    assert_eq!(tier.len(), 1);
    assert!(tier[0].message.contains("noko-x-reader") && tier[0].message.contains("noko-x-writer"));
    for name in ["middle", "service"] {
        assert!(
            v.iter()
                .any(|x| x.rule == RuleId::PluginCoupling && x.message.contains(name))
        );
    }
    assert_eq!(
        v.iter()
            .filter(|x| x.rule == RuleId::PluginCoupling)
            .count(),
        2
    );
}

#[test]
fn foundation_edges_are_explicitly_allowed_or_rejected() {
    for (source, target, allowed) in [
        ("noko-kinko", "noko-procrun", true),
        ("noko-kinko", "noko-redact", true),
        ("noko-httpx", "noko-clock", true),
        ("noko-retry", "noko-clock", true),
        ("noko-procrun", "noko-clock", true),
        ("noko-routine", "noko-clock", true),
        ("noko-sqlitex", "noko-fsafe", true),
        ("noko-fsafe", "noko-sqlitex", false),
        ("noko-routine", "noko-sqlitex", false),
        ("noko-cron", "noko-procrun", false),
    ] {
        let graph = WorkspaceGraph::new(vec![
            package(source, &format!("crates/foundation/{source}"), &[target]),
            package(target, &format!("crates/foundation/{target}"), &[]),
        ]);
        let violations = rules::check_graph(&graph);
        assert_eq!(
            has(&violations, RuleId::FoundationDeps),
            !allowed,
            "{source} -> {target}: {violations:?}"
        );
    }
}

#[test]
fn lint_and_literal_controls() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    write(
        root,
        "Cargo.toml",
        "[workspace.lints.rust]\nunsafe_code = 'forbid'\n",
    );
    write(
        root,
        "crates/foundation/foo/Cargo.toml",
        "[lints.rust]\nunsafe_code = 'deny'\n",
    );
    write(
        root,
        "crates/foundation/foo/src/lib.rs",
        "// #![allow(unsafe_code)]\nconst X: &str = r#\"#![allow(unsafe_code)]\"#;\n",
    );
    let graph = WorkspaceGraph::new(vec![package("foo", "crates/foundation/foo", &[])]);
    let v = rules::unsafe_code_boundary(root, &graph).unwrap();
    assert_eq!(v.len(), 1);
    write(
        root,
        "crates/foundation/foo/src/lib.rs",
        "#! [ allow ( unsafe_code ) ]\n",
    );
    assert_eq!(rules::unsafe_code_boundary(root, &graph).unwrap().len(), 2);
}

#[test]
fn filesystem_rules_and_exclusions() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    write(
        root,
        "src/lib.rs",
        "// std::env::var(\"x\")\nconst X: &str = r#\"std::env::vars_os()\"#;\n",
    );
    write(
        root,
        "crates/foundation/foo/build.rs",
        "std::env::var(\"TARGET\");",
    );
    write(
        root,
        "crates/foundation/foo/tests/test.rs",
        "std::env::var(\"X\");",
    );
    assert!(!has(
        &scan::check_files(root, &ArchConfig::default()).unwrap(),
        RuleId::EnvIsolation
    ));
    write(
        root,
        "src/lib.rs",
        "fn x() { std::env::var(\"x\"); std::env::vars_os(); }\n",
    );
    let v = scan::check_files(root, &ArchConfig::default()).unwrap();
    assert_eq!(
        v.iter().filter(|x| x.rule == RuleId::EnvIsolation).count(),
        2
    );
    write(
        root,
        "crates/foundation/foo/src/lib.rs",
        "fn x() { std::env::var(\"x\"); std::env::var_os(\"x\"); std::env::vars(); std::env::set_var(\"x\",\"y\"); }\n",
    );
    write(
        root,
        "crates/tooling/noko-parity/src/main.rs",
        "fn main() { std::env::var_os(\"HOME\"); }",
    );
    write(
        root,
        "crates/tooling/noko-parity/src/runner.rs",
        "fn run() { std::env::var_os(\"HOME\"); }",
    );
    let parity = scan::check_files(root, &ArchConfig::default()).unwrap();
    assert!(!parity.iter().any(|v| v.rule == RuleId::EnvIsolation
        && v.path == Path::new("crates/tooling/noko-parity/src/main.rs")));
    assert!(parity.iter().any(|v| v.rule == RuleId::EnvIsolation
        && v.path == Path::new("crates/tooling/noko-parity/src/runner.rs")));
    let crate_env = scan::check_files(root, &ArchConfig::default()).unwrap();
    let root_env: Vec<_> = crate_env
        .iter()
        .filter(|x| x.rule == RuleId::EnvIsolation && x.path == Path::new("src/lib.rs"))
        .collect();
    assert_eq!(root_env.len(), 2);
    for name in ["var", "vars_os"] {
        assert!(
            root_env
                .iter()
                .any(|x| x.message == format!("ambient environment call: {name}"))
        );
    }
    let crate_env: Vec<_> = crate_env
        .iter()
        .filter(|x| {
            x.rule == RuleId::EnvIsolation
                && x.path == Path::new("crates/foundation/foo/src/lib.rs")
        })
        .collect();
    assert_eq!(crate_env.len(), 4);
    for name in ["var", "var_os", "vars", "set_var"] {
        assert!(
            crate_env
                .iter()
                .any(|x| x.message == format!("ambient environment call: {name}"))
        );
    }
    write(
        root,
        "packaging/homebrew/units.toml",
        "description = 'gateway'\n",
    );
    write(root, "src/main.rs", &"// line\n".repeat(1000));
    write(root, "src/lib.rs", &"// line\n".repeat(1000));
    write(
        root,
        "crates/foundation/foo/src/big.rs",
        &"// line\n".repeat(1000),
    );
    let v = scan::check_files(root, &ArchConfig::default()).unwrap();
    assert!(has(&v, RuleId::GatewayBan));
    assert!(has(&v, RuleId::EnvIsolation));
    assert_eq!(
        v.iter()
            .filter(|x| x.rule == RuleId::FileLengthLimit)
            .count(),
        3
    );
}

#[test]
fn root_lint_scan_stays_within_package_targets() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    write(
        root,
        "Cargo.toml",
        "[workspace.lints.rust]\nunsafe_code = 'forbid'\n[lints]\nworkspace = true\n",
    );
    write(root, "src/lib.rs", "// clean\n");
    write(root, "target/generated.rs", "#![allow(unsafe_code)]\n");
    write(root, "crates/other/src/lib.rs", "#![allow(unsafe_code)]\n");
    let graph = WorkspaceGraph::new(vec![package("noko", "", &[])]);
    assert!(
        rules::unsafe_code_boundary(root, &graph)
            .unwrap()
            .is_empty()
    );
    write(root, "src/lib.rs", "#![allow(unsafe_code)]\n");
    assert_eq!(rules::unsafe_code_boundary(root, &graph).unwrap().len(), 1);
}

#[test]
fn wording_scope_and_code_after_tests() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    write(
        root,
        "bins/noko-x/src/main.rs",
        "// help = \"gateway\"\nlet internal = \"gateway\";\n#[cfg(test)] mod tests {}\n",
    );
    write(
        root,
        "packaging/homebrew/units.toml",
        "internal = 'gateway'\ndescription = 'clean'\n",
    );
    assert!(!has(
        &scan::check_files(root, &ArchConfig::default()).unwrap(),
        RuleId::GatewayBan
    ));
    write(
        root,
        "bins/noko-x/src/main.rs",
        "#[cfg(test)] mod tests {}\nlet help = \"gateway\";\n",
    );
    assert!(has(
        &scan::check_files(root, &ArchConfig::default()).unwrap(),
        RuleId::GatewayBan
    ));
    write(root, "bins/noko-x/src/main.rs", "// clean\n");
    write(
        root,
        "crates/foundation/noko-buildinfo/src/lib.rs",
        "#[cfg(test)] mod tests {}\npub fn format_version() -> String { format!(\"gateway\") }\n",
    );
    assert!(has(
        &scan::check_files(root, &ArchConfig::default()).unwrap(),
        RuleId::GatewayBan
    ));
}

#[test]
fn multiline_help_and_version_literals() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    write(
        root,
        "bins/noko-x/src/main.rs",
        "// help(\"gateway\")\nlet internal = \"gateway\";\n",
    );
    assert!(!has(
        &scan::check_files(root, &ArchConfig::default()).unwrap(),
        RuleId::GatewayBan
    ));
    write(
        root,
        "bins/noko-x/src/main.rs",
        "let cmd = cmd.help(\n  \"gateway\"\n);\n",
    );
    assert!(has(
        &scan::check_files(root, &ArchConfig::default()).unwrap(),
        RuleId::GatewayBan
    ));
    write(root, "bins/noko-x/src/main.rs", "// clean\n");
    write(
        root,
        "crates/foundation/noko-buildinfo/src/lib.rs",
        "const VERSION: &str =\n \"gateway\";\n",
    );
    assert!(has(
        &scan::check_files(root, &ArchConfig::default()).unwrap(),
        RuleId::GatewayBan
    ));
}

#[test]
fn char_literals_do_not_hide_boundary_violations() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    write(
        root,
        "Cargo.toml",
        "[workspace.lints.rust]\nunsafe_code = 'forbid'\n",
    );
    write(
        root,
        "crates/foundation/foo/Cargo.toml",
        "[lints]\nworkspace = true\n",
    );
    let path = "crates/foundation/foo/src/lib.rs";
    let graph = WorkspaceGraph::new(vec![package("foo", "crates/foundation/foo", &[])]);
    let controls = r##"const Q: char = '"'; const B: u8 = b'"';
const E: char = '\"'; const BE: u8 = b'\"';
const HEX: char = '\x22'; const U: char = '\u{22}'; const UNICODE: char = 'é';
fn f<'a>(_: &'a str) {}
/* /* #![allow(unsafe_code)] std::env::var("x") */ */
const N: &str = "#![allow(unsafe_code)] std::env::var(\"x\")";
const R: &str = r#"#![allow(unsafe_code)] std::env::vars_os()"#;
const BSTR: &[u8] = b"#![allow(unsafe_code)] std::env::var(x)";
const CSTR: &CStr = c"#![allow(unsafe_code)] std::env::var(x)";
"##;
    write(root, path, controls);
    assert!(
        rules::unsafe_code_boundary(root, &graph)
            .unwrap()
            .is_empty()
    );
    assert!(!has(
        &scan::check_files(root, &ArchConfig::default()).unwrap(),
        RuleId::EnvIsolation
    ));
    let source = format!(
        "{controls}\nmod x {{ #![allow(unsafe_code)] }}\nfn leak() {{ std::env::var(\"x\"); }}"
    );
    write(root, path, &source);
    assert_eq!(rules::unsafe_code_boundary(root, &graph).unwrap().len(), 1);
    assert_eq!(
        scan::check_files(root, &ArchConfig::default())
            .unwrap()
            .iter()
            .filter(|v| v.rule == RuleId::EnvIsolation)
            .count(),
        1
    );
    write(
        root,
        "crates/foundation/noko-buildinfo/src/lib.rs",
        "const Q: char = '\"';\npub fn format_version() -> String { format!(\"gateway\") }\n",
    );
    assert!(has(
        &scan::check_files(root, &ArchConfig::default()).unwrap(),
        RuleId::GatewayBan
    ));
}

#[test]
fn separate_quote_literals_preserve_code_and_mask_strings() {
    for prefix in [
        r#"'"'"#,
        r#"b'"'"#,
        r#"'\"'"#,
        r#"b'\"'"#,
        r#"'\x22'"#,
        r#"'\u{22}'"#,
        "'é'",
        "'a",
    ] {
        let text =
            format!("{prefix}; std::env::var(\"x\"); const S: &str = \"std::env::vars_os()\";");
        let code = scan::code_only(&text);
        assert!(code.contains("std::env::var("), "{prefix}: {code}");
        assert!(!code.contains("std::env::vars_os()"), "{prefix}: {code}");
    }
}

#[test]
fn workspace_root_paths_remain_relative() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .unwrap();
    let noncanonical = root.join("src/..");
    let mut roots = vec![noncanonical];
    let temp = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        let link = temp.path().join("workspace");
        std::os::unix::fs::symlink(root, &link).unwrap();
        roots.push(link);
    }
    for root in roots {
        let mut graph = WorkspaceGraph::load(&root).unwrap();
        assert!(
            graph
                .packages
                .iter()
                .any(|p| p.name == "noko" && p.path == Path::new(""))
        );
        assert!(
            graph
                .packages
                .iter()
                .any(|p| p.name == "noko-httpx"
                    && p.path == Path::new("crates/foundation/noko-httpx"))
        );
        let violations = check_workspace(&root).unwrap();
        assert!(
            violations.is_empty(),
            "workspace violations: {violations:#?}"
        );
        graph
            .packages
            .iter_mut()
            .find(|p| p.name == "noko-httpx")
            .unwrap()
            .dependencies
            .push("noko-archtest".into());
        assert!(has(&rules::check_graph(&graph), RuleId::FoundationDeps));
    }
    drop(temp);
}

#[test]
fn imported_environment_calls_are_detected() {
    let forms = [
        ("std::env::var::<&str>(\"x\");", "var"),
        ("use std::env; env::var_os(\"x\");", "var_os"),
        ("use std::env as e; e::vars();", "vars"),
        ("use std::{env as e}; e::vars_os();", "vars_os"),
        ("use std::env::set_var; set_var(\"x\", \"y\");", "set_var"),
        (
            "use std::env::{var as get, vars_os}; get(\"x\"); vars_os();",
            "var",
        ),
        (
            "use std::{env::{var_os as get, vars}}; get(\"x\"); vars();",
            "var_os",
        ),
        ("use std::env::*; vars_os();", "vars_os"),
        ("use std::{env, path::Path}; env::vars_os();", "vars_os"),
        (
            "use std::env::{self, var_os}; env::var(); var_os(\"x\");",
            "var_os",
        ),
        (
            "use std::{env::{self, var_os}, fs}; env::vars(); var_os(\"x\");",
            "vars",
        ),
        (
            "use std::{env as e, fs}; e::set_var(\"x\", \"y\");",
            "set_var",
        ),
        ("use std::env::{self as e}; e::var(\"x\");", "var"),
    ];
    for path in ["src/lib.rs", "crates/foundation/foo/src/lib.rs"] {
        for (source, name) in forms {
            let temp = tempfile::tempdir().unwrap();
            write(temp.path(), path, source);
            let v = scan::check_files(temp.path(), &ArchConfig::default()).unwrap();
            assert!(
                v.iter().any(|x| x.rule == RuleId::EnvIsolation
                    && x.path == Path::new(path)
                    && x.message == format!("ambient environment call: {name}")),
                "{path}: {source}: {v:?}"
            );
        }
    }
    let temp = tempfile::tempdir().unwrap();
    write(
        temp.path(),
        "src/lib.rs",
        "use std::env::{var, var as get}; var(\"a\"); get(\"b\"); std::env::var(\"c\");",
    );
    let v = scan::check_files(temp.path(), &ArchConfig::default()).unwrap();
    assert_eq!(
        v.iter()
            .filter(
                |x| x.rule == RuleId::EnvIsolation && x.message == "ambient environment call: var"
            )
            .count(),
        1
    );
    write(
        temp.path(),
        "src/lib.rs",
        "use std::env; env::temp_dir(); // env::var(\"x\")\n let s = \"std::env::vars()\";",
    );
    write(
        temp.path(),
        "crates/foundation/foo/build.rs",
        "use std::env; env::var(\"x\");",
    );
    assert!(!has(
        &scan::check_files(temp.path(), &ArchConfig::default()).unwrap(),
        RuleId::EnvIsolation
    ));
}

#[test]
fn unused_forbidden_environment_imports_are_rejected() {
    let forms = [
        ("use std::env::var;", "ambient environment call: var"),
        (
            "use std::env::{vars_os as all, var_os};",
            "ambient environment call: vars_os",
        ),
        (
            "use std::{env::{set_var as set, vars}, fs};",
            "ambient environment call: set_var",
        ),
        ("use std::env::*;", "ambient environment import: *"),
    ];
    for path in ["src/lib.rs", "crates/foundation/foo/src/lib.rs"] {
        for (source, message) in forms {
            let temp = tempfile::tempdir().unwrap();
            write(temp.path(), path, source);
            let violations = scan::check_files(temp.path(), &ArchConfig::default()).unwrap();
            assert!(
                violations.iter().any(|v| v.rule == RuleId::EnvIsolation
                    && v.path == Path::new(path)
                    && v.message == message),
                "{source}: {violations:?}"
            );
        }
    }
    let temp = tempfile::tempdir().unwrap();
    write(
        temp.path(),
        "src/lib.rs",
        "use std::env::{self, temp_dir}; /* use std::env::*; */",
    );
    assert!(!has(
        &scan::check_files(temp.path(), &ArchConfig::default()).unwrap(),
        RuleId::EnvIsolation
    ));
}

#[test]
fn plugin_tiers_and_manifest_forbids() {
    use std::collections::BTreeMap;
    let graph = WorkspaceGraph::new(vec![
        package(
            "noko-gmail-reader",
            "bins/noko-gmail-reader",
            &["noko-google-auth"],
        ),
        package("noko-google-auth", "crates/sdk/noko-google-auth", &[]),
        package(
            "noko-google-document-ocr-reader",
            "bins/noko-google-document-ocr-reader",
            &["noko-plugin-gocr-auth"],
        ),
        package(
            "noko-plugin-gocr-auth",
            "crates/plugins/google-document-ocr/auth",
            &[],
        ),
        package(
            "noko-plugin-gocr-write",
            "crates/plugins/google-document-ocr/write",
            &[],
        ),
        package(
            "noko-plugin-gocr-delete",
            "crates/plugins/google-document-ocr/delete",
            &[],
        ),
        package(
            "noko-google-docs-writer",
            "bins/noko-google-docs-writer",
            &["noko-plugin-gdocs-read"],
        ),
        package(
            "noko-plugin-gdocs-read",
            "crates/plugins/google-documents/read",
            &[],
        ),
        package(
            "noko-google-service-auth",
            "bins/noko-google-service-auth",
            &["noko-plugin-gservice-read"],
        ),
        package(
            "noko-plugin-gservice-read",
            "crates/plugins/google-service/read",
            &[],
        ),
    ]);
    assert!(!has(&rules::check_graph(&graph), RuleId::TierIsolation));
    let mut modified = graph.clone();
    let reader = modified
        .packages
        .iter_mut()
        .find(|p| p.name == "noko-google-document-ocr-reader")
        .unwrap();
    reader.dependencies.extend([
        "noko-plugin-gocr-write".into(),
        "noko-plugin-gocr-delete".into(),
    ]);
    let forbids = BTreeMap::from([
        (
            "noko-google-docs-writer".into(),
            vec!["noko-plugin-gdocs-read".into()],
        ),
        (
            "noko-google-service-auth".into(),
            vec!["noko-plugin-gservice-read".into()],
        ),
        (
            "noko-google-document-ocr-reader".into(),
            vec!["noko-plugin-gocr-write".into()],
        ),
    ]);
    let violations = rules::check_graph_with_forbids(&modified, &forbids);
    let tier: Vec<_> = violations
        .iter()
        .filter(|v| v.rule == RuleId::TierIsolation)
        .collect();
    assert_eq!(tier.len(), 4, "{tier:?}");
    for name in [
        "noko-plugin-gocr-write",
        "noko-plugin-gocr-delete",
        "noko-plugin-gdocs-read",
        "noko-plugin-gservice-read",
    ] {
        assert_eq!(tier.iter().filter(|v| v.message.contains(name)).count(), 1);
    }
}

#[test]
fn tier_forbids_load_and_transitive_cycles() {
    let temp = tempfile::tempdir().unwrap();
    assert!(rules::load_tier_forbids(temp.path()).unwrap().is_empty());
    write(
        temp.path(),
        "packaging/homebrew/units.toml",
        "[[units]]\ntier_forbids = { binary = ['blocked'] }\n[[units]]\ntier_forbids = { binary = ['also-blocked'] }\n",
    );
    let forbids = rules::load_tier_forbids(temp.path()).unwrap();
    assert_eq!(forbids["binary"], ["blocked", "also-blocked"]);
    let graph = WorkspaceGraph::new(vec![
        package("binary", "bins/binary", &["middle"]),
        package("middle", "crates/plugins/example/core", &["blocked"]),
        package("blocked", "crates/plugins/example/read", &["middle"]),
    ]);
    let violations = rules::check_graph_with_forbids(&graph, &forbids);
    assert_eq!(
        violations
            .iter()
            .filter(|v| v.rule == RuleId::TierIsolation)
            .count(),
        1
    );
    write(
        temp.path(),
        "packaging/homebrew/units.toml",
        "[[units]]\ntier_forbids = { binary = 'invalid' }\n",
    );
    assert!(rules::load_tier_forbids(temp.path()).is_err());
}

#[test]
fn sibling_plugin_isolation() {
    let graph = WorkspaceGraph::new(vec![
        package("gmail-core", "crates/plugins/gmail/core", &["service-core"]),
        package("gmail-read", "crates/plugins/gmail/read", &["gmail-core"]),
        package("service-core", "crates/plugins/google-service/core", &[]),
    ]);
    let violations = rules::check_graph(&graph);
    let coupling: Vec<_> = violations
        .iter()
        .filter(|v| v.rule == RuleId::PluginCoupling)
        .collect();
    assert_eq!(coupling.len(), 1);
    assert!(
        coupling[0].message.contains("gmail-core") && coupling[0].message.contains("service-core")
    );
}

#[test]
fn plugin_manifest_description_wording() {
    let temp = tempfile::tempdir().unwrap();
    write(
        temp.path(),
        "crates/plugins/gmail/noko-plugin.toml",
        "description = 'Gmail gateway'\n",
    );
    let violations = scan::check_files(temp.path(), &ArchConfig::default()).unwrap();
    assert!(violations.iter().any(|v| v.rule == RuleId::GatewayBan
        && v.path == Path::new("crates/plugins/gmail/noko-plugin.toml")));
    write(
        temp.path(),
        "crates/plugins/gmail/noko-plugin.toml",
        "description = 'Gmail client'\ninternal = 'gateway'\n",
    );
    assert!(!has(
        &scan::check_files(temp.path(), &ArchConfig::default()).unwrap(),
        RuleId::GatewayBan
    ));
}

#[test]
fn lower_layers_may_not_depend_on_app_or_tui() {
    // `crates/tui` does not exist yet, so the graph is synthetic.
    for source in [
        "crates/plugins/example/core",
        "crates/core/example",
        "crates/services/example",
    ] {
        for target in ["crates/app/target", "crates/tui/target"] {
            let graph = WorkspaceGraph::new(vec![
                package("source", source, &["target"]),
                package("target", target, &[]),
            ]);
            // Exactly one report per edge: plugins into app keep their
            // existing coupling rule.
            let expected =
                if source.starts_with("crates/plugins") && target.starts_with("crates/app") {
                    RuleId::PluginCoupling
                } else {
                    RuleId::LayerBoundary
                };
            let violations = rules::check_graph(&graph);
            assert_eq!(violations.len(), 1, "{source} -> {target}: {violations:?}");
            assert_eq!(violations[0].rule, expected, "{source} -> {target}");
            assert_eq!(violations[0].path, Path::new(source));
            assert_eq!(violations[0].message, "source may not depend on target");
        }
    }
}

#[test]
fn presentation_layers_may_depend_downwards_and_on_each_other() {
    for (source, target) in [
        ("crates/app/source", "crates/core/target"),
        ("crates/app/source", "crates/services/target"),
        ("crates/tui/source", "crates/app/target"),
        ("crates/tui/source", "crates/services/target"),
        ("bins/source", "crates/tui/target"),
        ("crates/services/source", "crates/core/target"),
        ("crates/core/source", "crates/application/target"),
    ] {
        let graph = WorkspaceGraph::new(vec![
            package("source", source, &["target"]),
            package("target", target, &[]),
        ]);
        let violations = rules::check_graph(&graph);
        assert!(
            !has(&violations, RuleId::LayerBoundary),
            "{source} -> {target}: {violations:?}"
        );
    }
}

#[test]
fn the_only_layer_exemption_is_exact_and_still_needed() {
    let events = "crates/services/noko-events";
    let app = "crates/app/noko-app-core";
    for (source, target, exempt) in [
        (events, app, true),
        (events, "crates/app/other", false),
        (events, "crates/tui/noko-app-core", false),
        ("crates/services/other", app, false),
        ("crates/core/noko-events", app, false),
    ] {
        let graph = WorkspaceGraph::new(vec![
            package("source", source, &["target"]),
            package("target", target, &[]),
        ]);
        assert_eq!(
            has(&rules::check_graph(&graph), RuleId::LayerBoundary),
            !exempt,
            "{source} -> {target}"
        );
    }
    // Remove the exemption together with the dependency it covers.
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .unwrap();
    let graph = WorkspaceGraph::load(root).unwrap();
    assert!(
        graph.packages.iter().any(|p| p.path == Path::new(events)
            && p.dependencies.iter().any(|name| name == "noko-app-core")),
        "stale layer boundary exemption"
    );
}
