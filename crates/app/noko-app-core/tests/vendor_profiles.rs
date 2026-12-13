#![forbid(unsafe_code)]

use noko_app_core::{
    editor::EditableCopies,
    vendor_select::{SelectedVendor, auto_select},
};
use std::{collections::BTreeMap, os::unix::fs::PermissionsExt};

fn executable(dir: &std::path::Path, name: &str) {
    let path = dir.join(name);
    std::fs::write(&path, b"#!/bin/sh\n").unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
}

#[test]
fn explicit_vendor_wins() {
    let tmp = tempfile::tempdir().unwrap();
    executable(tmp.path(), "codex");
    assert_eq!(
        auto_select(&[tmp.path().into()], &BTreeMap::new(), Some("claude")),
        Some(SelectedVendor::Claude)
    );
}

#[test]
fn path_order_codex_claude_cursor() {
    let tmp = tempfile::tempdir().unwrap();
    for name in ["cursor-agent", "claude", "codex"] {
        executable(tmp.path(), name);
    }
    let dirs = [tmp.path().into()];
    assert_eq!(
        auto_select(&dirs, &BTreeMap::new(), None),
        Some(SelectedVendor::Codex)
    );
    std::fs::remove_file(tmp.path().join("codex")).unwrap();
    assert_eq!(
        auto_select(&dirs, &BTreeMap::new(), None),
        Some(SelectedVendor::Claude)
    );
    std::fs::remove_file(tmp.path().join("claude")).unwrap();
    assert_eq!(
        auto_select(&dirs, &BTreeMap::new(), None),
        Some(SelectedVendor::CursorAcp)
    );
}

#[test]
fn env_fallback_order() {
    let mut env = BTreeMap::new();
    for name in ["CURSOR_API_KEY", "ANTHROPIC_API_KEY", "OPENAI_API_KEY"] {
        env.insert(name.to_owned(), "synthetic-key".to_owned());
    }
    assert_eq!(auto_select(&[], &env, None), Some(SelectedVendor::Codex));
    env.remove("OPENAI_API_KEY");
    assert_eq!(auto_select(&[], &env, None), Some(SelectedVendor::Claude));
    env.remove("ANTHROPIC_API_KEY");
    assert_eq!(
        auto_select(&[], &env, None),
        Some(SelectedVendor::CursorAcp)
    );
    env.insert("CLAUDE_API_KEY".to_owned(), "synthetic-key".to_owned());
    assert_eq!(auto_select(&[], &env, None), Some(SelectedVendor::Claude));
}

#[test]
fn cursor_selects_acp() {
    assert_eq!(auto_select(&[], &BTreeMap::new(), Some("unknown")), None);
    assert_eq!(auto_select(&[], &BTreeMap::new(), Some("")), None);
    assert_eq!(
        auto_select(&[], &BTreeMap::new(), Some("cursor")),
        Some(SelectedVendor::CursorAcp)
    );
}

#[test]
fn no_riela_fallback_read() {
    let tmp = tempfile::tempdir().unwrap();
    let legacy = tmp.path().join(".riela");
    std::fs::create_dir(&legacy).unwrap();
    assert!(noko_app_core::profiles::legacy_dir_present(tmp.path()));
    std::fs::write(legacy.join("default.toml"), "name = 'legacy'\n").unwrap();
    let app = tmp.path().canonicalize().unwrap().join("app");
    std::fs::create_dir_all(app.join("profiles")).unwrap();
    assert!(
        noko_app_core::profiles::load_profiles(&app)
            .unwrap()
            .is_empty()
    );
    std::fs::write(
        app.join("profiles/default.toml"),
        "name = 'local'\n[settings]\nvendor = 'codex'\n",
    )
    .unwrap();
    let profiles = noko_app_core::profiles::load_profiles(&app).unwrap();
    assert_eq!(
        profiles["default"].settings.vendor.as_deref(),
        Some("codex")
    );
    std::fs::write(app.join("profiles/default.toml"), "unknown = true\n").unwrap();
    assert!(matches!(
        noko_app_core::profiles::load_profiles(&app),
        Err(noko_app_core::error::HostPathError::Toml(_))
    ));
}

#[test]
fn editable_copy_roundtrip() {
    let copies = EditableCopies::new();
    let registry = |id: &str| (id == "example").then(|| b"name = 'example'\n".to_vec());
    assert!(
        matches!(copies.create("missing", &registry), Err(noko_app_core::error::HostPathError::Io(err)) if err.kind() == std::io::ErrorKind::NotFound)
    );
    copies.create("example", &registry).unwrap();
    assert!(copies.create("example", &registry).is_err());
    assert!(copies.create("../invalid", &registry).is_err());
    assert_eq!(
        copies.clone().read("example").unwrap(),
        b"name = 'example'\n"
    );
    assert_eq!(copies.read("example").unwrap(), b"name = 'example'\n");
    assert_eq!(copies.list().unwrap().len(), 1);
    copies.remove("example").unwrap();
    assert!(copies.read("example").is_err());
    assert!(copies.remove("example").is_err());
    assert!(copies.list().unwrap().is_empty());
}

#[test]
fn kiro_selects_acp() {
    let tmp = tempfile::tempdir().unwrap();
    executable(tmp.path(), "kiro-cli");
    assert_eq!(
        auto_select(&[tmp.path().into()], &BTreeMap::new(), None),
        Some(SelectedVendor::KiroAcp)
    );
    assert_eq!(
        auto_select(&[], &BTreeMap::new(), Some("kiro")),
        Some(SelectedVendor::KiroAcp)
    );
}

#[test]
fn opencode_selects_acp() {
    let tmp = tempfile::tempdir().unwrap();
    executable(tmp.path(), "opencode");
    assert_eq!(
        auto_select(&[tmp.path().into()], &BTreeMap::new(), None),
        Some(SelectedVendor::OpenCodeAcp)
    );
    for name in ["opencode", "opencode-acp"] {
        assert_eq!(
            auto_select(&[], &BTreeMap::new(), Some(name)),
            Some(SelectedVendor::OpenCodeAcp)
        );
    }
}

#[test]
fn pi_selects_rpc() {
    let tmp = tempfile::tempdir().unwrap();
    executable(tmp.path(), "pi");
    assert_eq!(
        auto_select(&[tmp.path().into()], &BTreeMap::new(), None),
        Some(SelectedVendor::PiRpc)
    );
    for name in ["pi", "pi-rpc"] {
        assert_eq!(
            auto_select(&[], &BTreeMap::new(), Some(name)),
            Some(SelectedVendor::PiRpc)
        );
    }
}

#[test]
fn muse_selects_acp_without_preempting_existing_executables() {
    let tmp = tempfile::tempdir().unwrap();
    executable(tmp.path(), "muse");
    let dirs = [tmp.path().into()];
    let env = BTreeMap::new();
    for name in ["muse", "muse-acp"] {
        assert_eq!(
            auto_select(&[], &env, Some(name)),
            Some(SelectedVendor::MuseAcp)
        );
    }
    assert_eq!(
        auto_select(&dirs, &env, None),
        Some(SelectedVendor::MuseAcp)
    );
    for (name, expected) in [
        ("codex", SelectedVendor::Codex),
        ("claude", SelectedVendor::Claude),
        ("cursor-agent", SelectedVendor::CursorAcp),
        ("kiro-cli", SelectedVendor::KiroAcp),
        ("opencode", SelectedVendor::OpenCodeAcp),
        ("pi", SelectedVendor::PiRpc),
    ] {
        executable(tmp.path(), name);
        assert_eq!(auto_select(&dirs, &env, None), Some(expected));
        std::fs::remove_file(tmp.path().join(name)).unwrap();
    }
}
