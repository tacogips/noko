use chrono::NaiveDate;
use noko_release_units::{
    manifest::{Manifest, Target, load_manifest},
    render::{render_cask, render_formula},
    triage::{FORBIDDEN_OVERRIDE_ENV_VARS, TriageRow, evaluate_audit, parse_triage_table},
    validate::{
        validate_manifest, validate_present_workspace_catalog, validate_w3_amend_01_bindings,
        validate_workspace_catalog,
    },
};
use std::{collections::BTreeMap, path::Path};
fn manifest() -> Manifest {
    load_manifest(Path::new("../../../packaging/homebrew/units.toml")).unwrap()
}
fn row() -> TriageRow {
    TriageRow {
        crate_name: "example".into(),
        advisory: "RUSTSEC-2026-0001".into(),
        reachable: "yes".into(),
        action: "accept".into(),
        reason: "reviewed".into(),
        review_date: "2026-12-01".into(),
    }
}
#[test]
fn live_and_mutated_catalog() {
    let m = manifest();
    assert!(validate_manifest(&m).is_ok(), "{:?}", validate_manifest(&m));
    assert_eq!(
        (
            m.units.len(),
            m.units.iter().map(|u| u.binaries.len()).sum::<usize>(),
            m.units.iter().map(|u| u.formulas.len()).sum::<usize>()
        ),
        (25, 61, 60)
    );
    assert_eq!(
        m.units
            .iter()
            .filter(|u| u.kind == noko_release_units::manifest::UnitKind::Cask)
            .count(),
        1
    );
    let mut bad = m.clone();
    bad.units[0].description = "gateway".into();
    assert!(validate_manifest(&bad).is_err());
    let mut bad = m.clone();
    bad.units
        .iter_mut()
        .find(|u| u.name == "noko-gmail")
        .unwrap()
        .tier_forbids
        .clear();
    assert!(validate_manifest(&bad).is_err());
    let mut bad = m.clone();
    bad.units
        .iter_mut()
        .find(|u| u.name == "noko-pdf")
        .unwrap()
        .tier_forbids
        .clear();
    assert!(validate_manifest(&bad).is_err());
    for required in ["noko-plugin-pdf-write", "noko-plugin-pdf-cli-full"] {
        let mut bad = m.clone();
        bad.units
            .iter_mut()
            .find(|u| u.name == "noko-pdf")
            .unwrap()
            .tier_forbids
            .get_mut("noko-pdf-reader")
            .unwrap()
            .retain(|rule| rule != required);
        assert!(validate_manifest(&bad).is_err(), "missing {required}");
    }
    let mut bad = m.clone();
    bad.units
        .iter_mut()
        .find(|u| u.name == "noko-apple")
        .unwrap()
        .targets
        .push(Target::LinuxX64);
    assert!(validate_manifest(&bad).is_err());
    let mut bad = m;
    bad.units.pop();
    assert!(validate_manifest(&bad).is_err());
}
#[test]
fn workspace_relational_checks() {
    let m = manifest();
    let tmp = tempfile::tempdir().unwrap();
    let bins = tmp.path().join("bins");
    let plugins = tmp.path().join("plugins");
    std::fs::create_dir_all(&bins).unwrap();
    for u in &m.units {
        for b in &u.binaries {
            std::fs::create_dir_all(bins.join(b)).unwrap();
        }
        if let Some(d) = &u.plugin_dir {
            let dir = plugins.join(d.strip_prefix("crates/plugins/").unwrap());
            std::fs::create_dir_all(&dir).unwrap();
            std::fs::write(
                dir.join("noko-plugin.toml"),
                format!(
                    "id = {:?}\n[[actions]]\nexecutable = {:?}\nworkflow_ids = [{:?}]\n",
                    u.name, u.binaries[0], u.name
                ),
            )
            .unwrap();
        }
    }
    assert!(
        validate_workspace_catalog(&m, &bins, &plugins).is_ok(),
        "{:?}",
        validate_workspace_catalog(&m, &bins, &plugins)
    );
    let x = plugins.join("x/noko-plugin.toml");
    let original = std::fs::read_to_string(&x).unwrap();
    std::fs::write(&x, "id='x'\n[[actions]]\nexecutable='missing'\n").unwrap();
    assert!(validate_workspace_catalog(&m, &bins, &plugins).is_err());
    std::fs::write(
        &x,
        "id='x'\n[[actions]]\nexecutable='noko-x-reader'\nworkflow_ids=['noko-gmail']\n",
    )
    .unwrap();
    assert!(validate_workspace_catalog(&m, &bins, &plugins).is_err());
    std::fs::write(&x, original).unwrap();
    std::fs::create_dir_all(plugins.join("apple")).unwrap();
    std::fs::write(plugins.join("apple/noko-plugin.toml"), "id='apple'").unwrap();
    assert!(validate_workspace_catalog(&m, &bins, &plugins).is_err());
    std::fs::remove_dir_all(plugins.join("apple")).unwrap();
    std::fs::create_dir_all(bins.join("unmapped")).unwrap();
    assert!(validate_workspace_catalog(&m, &bins, &plugins).is_err());
}
#[test]
fn homebrew_rendering() {
    let m = manifest();
    let checksums: BTreeMap<_, _> = [
        Target::DarwinArm64,
        Target::DarwinX64,
        Target::LinuxArm64,
        Target::LinuxX64,
    ]
    .into_iter()
    .map(|t| (t, "a".repeat(64)))
    .collect();
    for name in [
        "noko-google-document-ocr-reader",
        "noko-google-document-ocr",
        "noko-youtube-reader",
        "noko-youtube",
        "noko-gmail-reader",
        "noko-x-reader",
        "noko-webhooky",
        "noko-anydoc",
        "noko-pdf-reader",
        "noko-pdf",
        "noko-apple",
    ] {
        let output = render_formula(&m, name, "1.0", "https://example.org", &checksums).unwrap();
        assert!(output.contains("on_macos"));
        assert!(!output.to_lowercase().contains("gateway"));
        if name == "noko-apple" {
            assert!(!output.contains("on_linux"));
            assert!(output.contains("libexec.install \"NokoAppleNotifier.app\""));
        } else {
            assert!(output.contains("on_linux"));
        }
        assert!(output.contains(if name == "noko-x-reader" {
            "\"version\""
        } else {
            "\"--version\""
        }));
    }
    let apple = render_formula(&m, "noko-apple", "1.0", "https://example.org", &checksums).unwrap();
    assert_eq!(
        apple,
        format!(
            "class NokoApple < Formula\n  desc \"Standalone macOS Apple Calendar, Reminders, Notes, Mail, and Notification CLI tools\"\n  version \"1.0\"\n  on_macos do\n    on_arm do\n      url \"https://example.org/1.0/noko-apple-1.0-darwin-arm64.tar.gz\"\n      sha256 \"{}\"\n    end\n  end\n  def install\n    bin.install \"noko-apple\"\n    libexec.install \"NokoAppleNotifier.app\"\n  end\n  test do\n    system bin/\"noko-apple\", \"--version\"\n  end\nend\n",
            "a".repeat(64)
        )
    );
    let cask = render_cask(&m, "1.0", &"a".repeat(64)).unwrap();
    assert_eq!(
        cask,
        format!(
            "cask \"noko-app\" do\n  version \"1.0\"\n  sha256 \"{}\"\n  arch arm: \"arm64\"\n  url \"https://github.com/tacogips/noko/releases/download/v#{{version}}/noko-app-#{{version}}-darwin-#{{arch}}.tar.gz\"\n  name \"Noko\"\n  desc \"Native GPUI desktop application for noko\"\n  app \"Noko.app\"\nend\n",
            "a".repeat(64)
        )
    );
    assert!(cask.contains("app \"Noko.app\""));
    assert!(cask.contains("arch arm:"));
}
#[test]
fn audit_triage() {
    let today = NaiveDate::from_ymd_opt(2026, 11, 28).unwrap();
    let empty = r#"{"vulnerabilities":{"list":[]}}"#;
    let active = r#"{"vulnerabilities":{"list":[{"advisory":{"id":"RUSTSEC-2026-0001"}}]}}"#;
    for name in FORBIDDEN_OVERRIDE_ENV_VARS {
        let err = evaluate_audit(empty, &[], today, &[(name.into(), "".into())], true).unwrap_err();
        assert_eq!(
            err.to_string(),
            format!("audit: forbidden override environment variable set: {name}")
        );
    }
    assert!(evaluate_audit(active, &[], today, &[], true).is_err());
    assert!(evaluate_audit(active, &[row()], today, &[], true).is_ok());
    let mut unreachable = row();
    unreachable.reachable = "no".into();
    assert_eq!(
        evaluate_audit(active, &[unreachable], today, &[], true)
            .unwrap()
            .advisories,
        vec!["RUSTSEC-2026-0001"]
    );
    let mut invalid_reachability = row();
    invalid_reachability.reachable = "unknown".into();
    assert!(evaluate_audit(active, &[invalid_reachability], today, &[], true).is_err());
    let populated = "### 3.3 Active Vulnerability Triage Table\n\
| Crate | Advisory | Reachable | Action | Reason | Review Date |\n\
|-------|----------|-----------|--------|--------|-------------|\n\
| example | RUSTSEC-2026-0001 | no | accept | unreachable path | 2026-12-01 |\n";
    let parsed = parse_triage_table(populated).unwrap();
    assert_eq!(parsed.len(), 1);
    assert_eq!(parsed[0].reachable, "no");
    assert_eq!(
        evaluate_audit(active, &parsed, today, &[], true)
            .unwrap()
            .advisories,
        vec!["RUSTSEC-2026-0001"]
    );
    let mut r = row();
    r.review_date = "2026-01-01".into();
    assert!(evaluate_audit(active, &[r], today, &[], true).is_err());
    let mut r = row();
    r.advisory = "RUSTSEC-2026-*".into();
    assert!(evaluate_audit(active, &[r], today, &[], true).is_err());
    for action in ["upgrade", "replace"] {
        let mut r = row();
        r.action = action.into();
        assert!(evaluate_audit(active, &[r], today, &[], true).is_err());
    }
    assert!(evaluate_audit("{", &[], today, &[], true).is_err());
    let source = std::fs::read_to_string("../../../design-docs/specs/dependencies.md").unwrap();
    let rows = parse_triage_table(&source).unwrap();
    // The design table carries the owner-approved chrono/chrono-tz accept rows
    // (D-OWNER-1.0-RESOLUTIONS item 6); each must be an accept row.
    let advisories: Vec<_> = rows.iter().map(|row| row.advisory.as_str()).collect();
    assert_eq!(advisories, ["RUSTSEC-2026-0543", "RUSTSEC-2026-0555"]);
    assert!(rows.iter().all(|row| row.action == "accept"));
    assert!(evaluate_audit(empty, &[], today, &[], true).is_ok());
}

#[test]
fn incremental_catalog_and_tier_bindings() {
    let m = manifest();
    let tmp = tempfile::tempdir().unwrap();
    let bins = tmp.path().join("bins");
    let plugins = tmp.path().join("plugins");
    assert!(validate_present_workspace_catalog(&m, &bins, &plugins).is_ok());
    std::fs::create_dir_all(&bins).unwrap();
    std::fs::create_dir_all(&plugins).unwrap();
    assert!(validate_present_workspace_catalog(&m, &bins, &plugins).is_ok());
    for name in [
        "noko-google-document-ocr-reader",
        "noko-google-document-ocr-writer",
        "noko-google-document-ocr-deleter",
        "noko-google-document-ocr",
        "noko-youtube-reader",
        "noko-youtube",
    ] {
        std::fs::create_dir_all(bins.join(name)).unwrap();
    }
    let ocr = "id='ocr'\n[[actions]]\nname='read'\nexecutable='noko-google-document-ocr-reader'\nworkflow_ids=['noko/google-document-ocr-read']\n[[actions]]\nname='write'\nexecutable='noko-google-document-ocr-writer'\nworkflow_ids=['noko/google-document-ocr-write']\n[[actions]]\nname='delete'\nexecutable='noko-google-document-ocr-deleter'\nworkflow_ids=['noko/google-document-ocr-delete']\n";
    let youtube = "id='youtube'\n[[actions]]\nname='read'\nexecutable='noko-youtube-reader'\nworkflow_ids=['noko/youtube-read','riela/youtube-gateway-read']\n[[actions]]\nname='collect'\nexecutable='noko-youtube-reader'\nworkflow_ids=['noko/youtube-collect','riela/youtube-collect']\n[[actions]]\nname='write'\nexecutable='noko-youtube'\nworkflow_ids=['noko/youtube-write']\n";
    for (dir, text) in [("google-document-ocr", ocr), ("youtube", youtube)] {
        std::fs::create_dir_all(plugins.join(dir)).unwrap();
        std::fs::write(plugins.join(dir).join("noko-plugin.toml"), text).unwrap();
    }
    assert!(
        validate_present_workspace_catalog(&m, &bins, &plugins).is_ok(),
        "{:?}",
        validate_present_workspace_catalog(&m, &bins, &plugins)
    );
    for (dir, original, variants) in [
        (
            "google-document-ocr",
            ocr,
            vec![
                ocr.replace(
                    "noko-google-document-ocr-reader'",
                    "noko-google-document-ocr'",
                ),
                ocr.replace(
                    "noko-google-document-ocr-writer'",
                    "noko-google-document-ocr'",
                ),
                ocr.replace(
                    "noko-google-document-ocr-deleter'",
                    "noko-google-document-ocr'",
                ),
                ocr.replace("name='read'", "name='fetch'"),
                ocr.replace("name='read'\n", ""),
            ],
        ),
        (
            "youtube",
            youtube,
            vec![
                youtube.replacen("noko-youtube-reader'", "noko-youtube'", 1),
                youtube.replace(
                    "name='collect'\nexecutable='noko-youtube-reader'",
                    "name='collect'\nexecutable='noko-youtube'",
                ),
                youtube.replace("name='collect'", "name='fetch'"),
                youtube.replace("name='read'\n", ""),
            ],
        ),
    ] {
        let path = plugins.join(dir).join("noko-plugin.toml");
        for bad in variants {
            std::fs::write(&path, bad).unwrap();
            assert!(validate_w3_amend_01_bindings(&plugins).is_err());
            assert!(validate_present_workspace_catalog(&m, &bins, &plugins).is_err());
        }
        std::fs::write(path, original).unwrap();
    }
    std::fs::create_dir_all(bins.join("unknown")).unwrap();
    assert!(validate_present_workspace_catalog(&m, &bins, &plugins).is_err());
    assert!(
        validate_present_workspace_catalog(
            &m,
            Path::new("../../../bins"),
            Path::new("../../../crates/plugins")
        )
        .is_ok()
    );
}

#[test]
fn broker_exclusion_and_standalone_apple() {
    let m = manifest();
    let tmp = tempfile::tempdir().unwrap();
    let bins = tmp.path().join("bins");
    let plugins = tmp.path().join("plugins");
    for unit in &m.units {
        for binary in &unit.binaries {
            std::fs::create_dir_all(bins.join(binary)).unwrap();
        }
        if let Some(dir) = &unit.plugin_dir {
            let path = plugins.join(dir.strip_prefix("crates/plugins/").unwrap());
            std::fs::create_dir_all(&path).unwrap();
            std::fs::write(
                path.join("noko-plugin.toml"),
                format!(
                    "id = {:?}\n[[actions]]\nexecutable = {:?}\nworkflow_ids = [{:?}]\n",
                    unit.name, unit.binaries[0], unit.name
                ),
            )
            .unwrap();
        }
    }
    // These existing plugins have additional tier-binding requirements.
    let ocr = "id='ocr'\n[[actions]]\nname='read'\nexecutable='noko-google-document-ocr-reader'\nworkflow_ids=['noko/google-document-ocr-read']\n[[actions]]\nname='write'\nexecutable='noko-google-document-ocr-writer'\nworkflow_ids=['noko/google-document-ocr-write']\n[[actions]]\nname='delete'\nexecutable='noko-google-document-ocr-deleter'\nworkflow_ids=['noko/google-document-ocr-delete']\n";
    let youtube = "id='youtube'\n[[actions]]\nname='read'\nexecutable='noko-youtube-reader'\nworkflow_ids=['noko/youtube-read','riela/youtube-gateway-read']\n[[actions]]\nname='collect'\nexecutable='noko-youtube-reader'\nworkflow_ids=['noko/youtube-collect','riela/youtube-collect']\n[[actions]]\nname='write'\nexecutable='noko-youtube'\nworkflow_ids=['noko/youtube-write']\n";
    std::fs::write(plugins.join("google-document-ocr/noko-plugin.toml"), ocr).unwrap();
    std::fs::write(plugins.join("youtube/noko-plugin.toml"), youtube).unwrap();
    std::fs::create_dir_all(plugins.join("apple/core")).unwrap();
    assert!(validate_workspace_catalog(&m, &bins, &plugins).is_ok());
    assert!(validate_present_workspace_catalog(&m, &bins, &plugins).is_ok());

    let apple_manifest = plugins.join("apple/noko-plugin.toml");
    std::fs::write(&apple_manifest, "id='apple'\n").unwrap();
    for result in [
        validate_workspace_catalog(&m, &bins, &plugins),
        validate_present_workspace_catalog(&m, &bins, &plugins),
    ] {
        assert!(
            result
                .unwrap_err()
                .iter()
                .any(|error| error.0.contains("Apple workflow binding forbidden"))
        );
    }
    std::fs::remove_file(apple_manifest).unwrap();

    for plugin in ["meta-marketing", "x"] {
        let path = plugins.join(plugin).join("noko-plugin.toml");
        let original = std::fs::read_to_string(&path).unwrap();
        for section in ["actions", "events", "startup"] {
            std::fs::write(
                &path,
                format!("{original}\n[[{section}]]\nexecutable='noko-meta-marketing-trusted-head-broker'\n"),
            )
            .unwrap();
            for result in [
                validate_workspace_catalog(&m, &bins, &plugins),
                validate_present_workspace_catalog(&m, &bins, &plugins),
            ] {
                assert!(
                    result
                        .unwrap_err()
                        .iter()
                        .any(|error| error.0.contains("forbidden workflow executable")),
                    "{plugin} {section}"
                );
            }
        }
        std::fs::write(path, original).unwrap();
    }
    std::fs::create_dir_all(plugins.join("unknown-plugin")).unwrap();
    assert!(
        validate_present_workspace_catalog(&m, &bins, &plugins)
            .unwrap_err()
            .iter()
            .any(|error| error.0.contains("unmapped plugin unknown-plugin"))
    );
}
