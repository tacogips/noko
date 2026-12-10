#![cfg(target_os = "macos")]

use std::{
    fs,
    os::unix::{fs::PermissionsExt, net::UnixListener},
    process::Command,
};

// macOS limits Unix-domain socket paths to 103 bytes; its default TMPDIR can
// already consume most of that space before the plugin socket is appended.
fn short_socket_tempdir() -> tempfile::TempDir {
    tempfile::Builder::new()
        .prefix("nk-pt-")
        .tempdir_in("/private/tmp")
        .unwrap()
}

#[test]
fn write_command_requires_owner_approval_at_link() {
    let temp = short_socket_tempdir();
    let base = temp.path().canonicalize().unwrap();
    let source = base.join("source");
    fs::create_dir_all(source.join("bin")).unwrap();
    fs::write(
        source.join("noko-plugin.toml"),
        r#"id = "fixture"
name = "Fixture"
version = "1.0.0"
[[commands]]
name = "writer"
executable = "bin/run"
cwd_access = "write"
"#,
    )
    .unwrap();
    let binary = source.join("bin/run");
    fs::write(&binary, b"#!/bin/sh\nprintf approved > result\n").unwrap();
    fs::set_permissions(&binary, fs::Permissions::from_mode(0o700)).unwrap();
    for approved in [false, true] {
        let home = base.join(if approved { "approved" } else { "unapproved" });
        fs::create_dir_all(home.join(".noko/nokoapp/plugin")).unwrap();
        for directory in [
            &home,
            &home.join(".noko"),
            &home.join(".noko/nokoapp"),
            &home.join(".noko/nokoapp/plugin"),
        ] {
            fs::set_permissions(directory, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let _socket =
            UnixListener::bind(home.join(".noko/nokoapp/plugin/plugin-api.sock")).unwrap();
        let project = base.join(if approved {
            "approved-project"
        } else {
            "unapproved-project"
        });
        fs::create_dir(&project).unwrap();
        let run = |args: &[&str]| {
            Command::new(env!("CARGO_BIN_EXE_noko"))
                .args(args)
                .env("HOME", &home)
                .env("NOKO_STATE_DIR", home.join("state"))
                .current_dir(&project)
                .output()
                .unwrap()
        };
        let mut args = vec!["plugin", "link", source.to_str().unwrap()];
        if approved {
            args.extend(["--trust", "write", "--yes"]);
        }
        let link = run(&args);
        assert!(link.status.success(), "{link:?}");
        let action = run(&["plugin", "exec", "writer", "--grant-cwd", "write"]);
        if approved {
            assert!(action.status.success(), "{action:?}");
            assert_eq!(fs::read(project.join("result")).unwrap(), b"approved");
        } else {
            assert!(!action.status.success(), "{action:?}");
            assert!(!project.join("result").exists());
            assert!(
                String::from_utf8_lossy(&action.stderr).contains("trust tier"),
                "{action:?}"
            );
            let declined = run(&["plugin", "trust", "fixture", "--tier", "write"]);
            assert!(!declined.status.success(), "{declined:?}");
            let trusted = run(&["plugin", "trust", "fixture", "--tier", "write", "--yes"]);
            assert!(trusted.status.success(), "{trusted:?}");
            assert!(
                String::from_utf8_lossy(&trusted.stderr).contains("Required trust tier: write")
            );
            let action = run(&["plugin", "exec", "writer", "--grant-cwd", "write"]);
            assert!(action.status.success(), "{action:?}");
            assert_eq!(fs::read(project.join("result")).unwrap(), b"approved");
        }
    }
}

#[test]
fn write_action_requires_trust_then_runs() {
    let temp = short_socket_tempdir();
    let base = temp.path().canonicalize().unwrap();
    let source = base.join("source");
    let home = base.join("home");
    let project = base.join("project");
    fs::create_dir_all(source.join("bin")).unwrap();
    fs::create_dir(&home).unwrap();
    fs::create_dir(&project).unwrap();
    fs::set_permissions(&home, fs::Permissions::from_mode(0o700)).unwrap();
    fs::write(source.join("noko-plugin.toml"), "id='fixture'\nname='Fixture'\nversion='1.0.0'\n[[actions]]\nname='write'\nexecutable='bin/run'\nworkflow_ids=['noko/fixture-write']\nhost_scopes=['tasks:write']\n").unwrap();
    let binary = source.join("bin/run");
    fs::write(&binary, b"#!/bin/sh\nprintf approved\n").unwrap();
    fs::set_permissions(&binary, fs::Permissions::from_mode(0o700)).unwrap();
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &home)
            .env("NOKO_STATE_DIR", home.join("state"))
            .current_dir(&project)
            .output()
            .unwrap()
    };
    assert!(
        run(&["plugin", "link", source.to_str().unwrap()])
            .status
            .success()
    );
    let before = run(&["plugin", "action", "fixture", "write"]);
    assert!(!before.status.success(), "{before:?}");
    assert!(
        String::from_utf8_lossy(&before.stderr).contains("noko plugin trust fixture"),
        "{before:?}"
    );
    let trust = run(&["plugin", "trust", "fixture", "--tier", "write", "--yes"]);
    assert!(trust.status.success(), "{trust:?}");
    let after = run(&["plugin", "action", "fixture", "write"]);
    assert!(after.status.success(), "{after:?}");
    assert_eq!(after.stdout, b"approved");
}

#[test]
fn update_widening_requires_confirmation_and_keeps_old_tier() {
    let temp = short_socket_tempdir();
    let base = temp.path().canonicalize().unwrap();
    let home = base.join("home");
    let project = base.join("project");
    let first = base.join("first");
    let second = base.join("second");
    for dir in [&home, &project, &first, &second] {
        fs::create_dir(dir).unwrap();
    }
    fs::set_permissions(&home, fs::Permissions::from_mode(0o700)).unwrap();
    for (source, access) in [(&first, "read"), (&second, "write")] {
        fs::create_dir(source.join("bin")).unwrap();
        fs::write(source.join("noko-plugin.toml"), format!("id='fixture'\nname='Fixture'\nversion='1.0.0'\n[[commands]]\nname='writer'\nexecutable='bin/run'\ncwd_access='{access}'\n")).unwrap();
        let binary = source.join("bin/run");
        fs::write(&binary, b"#!/bin/sh\nprintf approved > result\n").unwrap();
        fs::set_permissions(binary, fs::Permissions::from_mode(0o700)).unwrap();
    }
    fs::create_dir_all(home.join(".noko/nokoapp/plugin")).unwrap();
    for dir in [
        &home.join(".noko"),
        &home.join(".noko/nokoapp"),
        &home.join(".noko/nokoapp/plugin"),
    ] {
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let _socket = UnixListener::bind(home.join(".noko/nokoapp/plugin/plugin-api.sock")).unwrap();
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &home)
            .env("NOKO_STATE_DIR", home.join("state"))
            .current_dir(&project)
            .output()
            .unwrap()
    };
    let install = run(&["plugin", "install", first.to_str().unwrap()]);
    assert!(install.status.success(), "{install:?}");
    let declined = run(&["plugin", "update", "fixture", second.to_str().unwrap()]);
    assert!(!declined.status.success(), "{declined:?}");
    assert!(String::from_utf8_lossy(&declined.stderr).contains("confirmation"));
    let update = run(&[
        "plugin",
        "update",
        "fixture",
        second.to_str().unwrap(),
        "--yes",
    ]);
    assert!(update.status.success(), "{update:?}");
    let before = run(&["plugin", "exec", "writer", "--grant-cwd", "write"]);
    assert!(!before.status.success(), "{before:?}");
    assert!(
        String::from_utf8_lossy(&before.stderr).contains("noko plugin trust fixture"),
        "{before:?}"
    );
    let trust = run(&["plugin", "trust", "fixture", "--tier", "write", "--yes"]);
    assert!(trust.status.success(), "{trust:?}");
    let after = run(&["plugin", "exec", "writer", "--grant-cwd", "write"]);
    assert!(after.status.success(), "{after:?}");
}

#[test]
fn legacy_write_command_migrates_and_notifies_on_list_and_launch() {
    let temp = short_socket_tempdir();
    let base = temp.path().canonicalize().unwrap();
    let home = base.join("home");
    let project = base.join("project");
    let source = base.join("source");
    fs::create_dir_all(source.join("bin")).unwrap();
    fs::create_dir(&project).unwrap();
    fs::create_dir_all(home.join(".noko/nokoapp/plugin")).unwrap();
    for dir in [
        &home,
        &home.join(".noko"),
        &home.join(".noko/nokoapp"),
        &home.join(".noko/nokoapp/plugin"),
    ] {
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let _socket = UnixListener::bind(home.join(".noko/nokoapp/plugin/plugin-api.sock")).unwrap();
    fs::write(source.join("noko-plugin.toml"), "id='fixture'\nname='Fixture'\nversion='1.0.0'\n[[commands]]\nname='writer'\nexecutable='bin/run'\ncwd_access='write'\n").unwrap();
    let binary = source.join("bin/run");
    fs::write(&binary, b"#!/bin/sh\nprintf migrated > result\n").unwrap();
    fs::set_permissions(binary, fs::Permissions::from_mode(0o700)).unwrap();
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &home)
            .env("NOKO_STATE_DIR", home.join("state"))
            .current_dir(&project)
            .output()
            .unwrap()
    };
    let linked = run(&["plugin", "link", source.to_str().unwrap()]);
    assert!(linked.status.success(), "{linked:?}");
    let registry = home.join(".noko/plugins/registry.json");
    let mut data: serde_json::Value =
        serde_json::from_slice(&fs::read(&registry).unwrap()).unwrap();
    let record = data["records"][0].as_object_mut().unwrap();
    record.remove("trust_tier");
    record.remove("binary_digests");
    fs::write(&registry, serde_json::to_vec(&data).unwrap()).unwrap();
    let list = run(&["plugin", "list"]);
    assert!(list.status.success(), "{list:?}");
    assert!(String::from_utf8_lossy(&list.stderr).contains("noko plugin trust"));
    let listed_again = run(&["plugin", "list"]);
    assert!(listed_again.status.success(), "{listed_again:?}");
    assert!(!String::from_utf8_lossy(&listed_again.stderr).contains("noko plugin trust"));
    let launched = run(&["plugin", "exec", "writer", "--grant-cwd", "write"]);
    assert!(launched.status.success(), "{launched:?}");
    assert!(!String::from_utf8_lossy(&launched.stderr).contains("noko plugin trust"));
    assert_eq!(fs::read(project.join("result")).unwrap(), b"migrated");
}

#[test]
fn list_continues_when_legacy_plugin_cannot_be_migrated() {
    let temp = short_socket_tempdir();
    let base = temp.path().canonicalize().unwrap();
    let home = base.join("home");
    let project = base.join("project");
    fs::create_dir(&home).unwrap();
    fs::create_dir(&project).unwrap();
    fs::set_permissions(&home, fs::Permissions::from_mode(0o700)).unwrap();
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &home)
            .env("NOKO_STATE_DIR", home.join("state"))
            .current_dir(&project)
            .output()
            .unwrap()
    };
    for id in ["damaged", "healthy"] {
        let source = base.join(id);
        fs::create_dir(&source).unwrap();
        fs::write(
            source.join("noko-plugin.toml"),
            format!("id='{id}'\nname='{id}'\nversion='1.0.0'\n"),
        )
        .unwrap();
        let linked = run(&["plugin", "link", source.to_str().unwrap()]);
        assert!(linked.status.success(), "{linked:?}");
    }
    let registry = home.join(".noko/plugins/registry.json");
    let mut data: serde_json::Value =
        serde_json::from_slice(&fs::read(&registry).unwrap()).unwrap();
    for record in data["records"].as_array_mut().unwrap() {
        let record = record.as_object_mut().unwrap();
        record.remove("trust_tier");
        record.remove("binary_digests");
    }
    fs::write(&registry, serde_json::to_vec(&data).unwrap()).unwrap();
    fs::write(base.join("damaged/noko-plugin.toml"), "invalid = [").unwrap();

    for args in [
        &["plugin", "list"][..],
        &["plugin", "list", "--output", "json"],
    ] {
        let list = run(args);
        assert!(list.status.success(), "{list:?}");
        assert!(
            String::from_utf8_lossy(&list.stdout).contains("healthy"),
            "{list:?}"
        );
        assert!(
            String::from_utf8_lossy(&list.stderr).contains("plugin damaged"),
            "{list:?}"
        );
    }
    let data: serde_json::Value = serde_json::from_slice(&fs::read(&registry).unwrap()).unwrap();
    let records = data["records"].as_array().unwrap();
    let damaged = records.iter().find(|r| r["id"] == "damaged").unwrap();
    let healthy = records.iter().find(|r| r["id"] == "healthy").unwrap();
    assert!(
        damaged
            .get("trust_tier")
            .is_none_or(serde_json::Value::is_null)
    );
    assert!(
        healthy
            .get("trust_tier")
            .is_some_and(|tier| !tier.is_null())
    );
}

#[test]
fn legacy_write_install_updates_without_downgrading_trust() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let home = base.join("home");
    let project = base.join("project");
    let source = base.join("source");
    fs::create_dir_all(source.join("bin")).unwrap();
    fs::create_dir(&home).unwrap();
    fs::create_dir(&project).unwrap();
    fs::set_permissions(&home, fs::Permissions::from_mode(0o700)).unwrap();
    fs::write(source.join("noko-plugin.toml"), "id='fixture'\nname='Fixture'\nversion='1.0.0'\n[[commands]]\nname='writer'\nexecutable='bin/run'\ncwd_access='write'\n").unwrap();
    let binary = source.join("bin/run");
    fs::write(&binary, b"#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(binary, fs::Permissions::from_mode(0o700)).unwrap();
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &home)
            .env("NOKO_STATE_DIR", home.join("state"))
            .current_dir(&project)
            .output()
            .unwrap()
    };
    let install = run(&["plugin", "install", source.to_str().unwrap()]);
    assert!(install.status.success(), "{install:?}");
    let registry = home.join(".noko/plugins/registry.json");
    let mut data: serde_json::Value =
        serde_json::from_slice(&fs::read(&registry).unwrap()).unwrap();
    let record = data["records"][0].as_object_mut().unwrap();
    record.remove("trust_tier");
    record.remove("binary_digests");
    fs::write(&registry, serde_json::to_vec(&data).unwrap()).unwrap();
    let update = run(&["plugin", "update", "fixture", source.to_str().unwrap()]);
    assert!(update.status.success(), "{update:?}");
    let data: serde_json::Value = serde_json::from_slice(&fs::read(&registry).unwrap()).unwrap();
    assert_eq!(data["records"][0]["trust_tier"], "Write");
    let list = run(&["plugin", "list"]);
    assert!(list.status.success(), "{list:?}");
    assert!(String::from_utf8_lossy(&list.stderr).contains("noko plugin trust"));
}
