#![forbid(unsafe_code)]

use noko_app_core::paths::HostPaths;
use std::os::unix::fs::{PermissionsExt, symlink};

/// A short root: the slice TMPDIR can exceed the Unix socket path limit.
fn short_root() -> tempfile::TempDir {
    tempfile::Builder::new()
        .prefix("nk-ac-")
        .tempdir_in("/tmp")
        .unwrap()
}

#[test]
fn socket_paths_exact() {
    let paths = HostPaths {
        app_root: "/tmp/noko".into(),
    };
    assert_eq!(
        paths.control_socket_path().unwrap(),
        paths.app_root.join("control.sock")
    );
    assert_eq!(
        paths.control_secret_path(),
        paths.app_root.join("operator/control.secret")
    );
    assert_eq!(
        paths.plugin_socket_path().unwrap(),
        paths.app_root.join("plugin/plugin-api.sock")
    );
    assert_eq!(paths.sessions_store_dir(), paths.app_root.join("sessions"));
}

#[tokio::test]
async fn ensure_layout_modes_0700_0600() {
    let tmp = short_root();
    let paths = HostPaths {
        app_root: tmp.path().canonicalize().unwrap().join("app"),
    };
    paths.ensure_layout().unwrap();
    for name in ["operator", "plugin", "logs", "profiles", "containers"] {
        assert!(paths.app_root.join(name).is_dir());
    }
    assert!(!paths.app_root.join("workflows").exists());
    assert!(!paths.app_root.join("workflows/editable").exists());
    for dir in [
        &paths.app_root,
        &paths.logs_dir(),
        paths.control_secret_path().parent().unwrap(),
        paths.plugin_socket_path().unwrap().parent().unwrap(),
    ] {
        assert_eq!(
            std::fs::metadata(dir).unwrap().permissions().mode() & 0o777,
            0o700
        );
    }
    let mut supervisor =
        noko_app_core::supervisor::Supervisor::new(paths.logs_dir(), noko_redact::Redactor::new())
            .unwrap();
    supervisor.spawn(
        "mode",
        noko_app_core::supervisor::RestartPolicy::Never,
        std::sync::Arc::new(|| Box::pin(async { Ok(()) })),
    );
    tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    supervisor.shutdown(std::time::Duration::from_secs(1)).await;
    assert_eq!(
        std::fs::metadata(paths.logs_dir().join("supervisor.jsonl"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
}

#[test]
fn rejects_symlinked_app_root() {
    let tmp = short_root();
    let base = tmp.path().canonicalize().unwrap();
    HostPaths {
        app_root: base.join("control"),
    }
    .ensure_layout()
    .unwrap();
    let target = base.join("target");
    std::fs::create_dir(&target).unwrap();
    let root = base.join("link");
    symlink(target, &root).unwrap();
    assert!(matches!(
        HostPaths { app_root: root }.ensure_layout(),
        Err(noko_app_core::error::HostPathError::Filesystem(
            noko_fsafe::FsafeError::Symlink
        ))
    ));
}

#[test]
fn socket_path_too_long_rejected() {
    let limit = if cfg!(target_os = "macos") { 104 } else { 108 };
    for suffix in ["control.sock", "plugin/plugin-api.sock"] {
        let root = format!("/{}", "x".repeat(limit - 1 - suffix.len() - 2));
        let paths = HostPaths {
            app_root: root.clone().into(),
        };
        let result = if suffix == "control.sock" {
            paths.control_socket_path()
        } else {
            paths.plugin_socket_path()
        };
        assert_eq!(result.unwrap().as_os_str().len(), limit - 1);
        let paths = HostPaths {
            app_root: format!("{root}x").into(),
        };
        let result = if suffix == "control.sock" {
            paths.control_socket_path()
        } else {
            paths.plugin_socket_path()
        };
        assert!(matches!(
            result,
            Err(noko_app_core::error::HostPathError::SocketPathTooLong)
        ));
    }
}
