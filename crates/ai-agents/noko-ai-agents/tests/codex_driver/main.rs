mod approvals;
#[cfg(unix)]
mod home;
#[cfg(unix)]
mod homeauth;
#[cfg(unix)]
mod homeauth_extra;
#[cfg(unix)]
mod live_follow_up;
mod rate_limits;
#[cfg(unix)]
mod resume;
#[cfg(unix)]
mod session;
mod stderr_limits;
#[cfg(unix)]
mod usage;

use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};

use noko_acp::transport::{Transport, new_memory_pipe};
use noko_ai_agents::driver::codex::appserver::{
    CodexIngressFilterTransport, MAX_CODEX_FRAME_BYTES,
};
use tokio::io::AsyncWriteExt;

#[tokio::test]
async fn banner_is_dropped_without_reply_and_notification_is_delivered() {
    let (client, peer) = new_memory_pipe(4);
    let overflow = Arc::new(AtomicBool::new(false));
    let filter = CodexIngressFilterTransport::new(Arc::new(client), overflow.clone());
    peer.write_line(b"startup banner").await.unwrap();
    let notification = br#"{"method":"event","params":{}}"#;
    peer.write_line(notification).await.unwrap();
    assert_eq!(
        filter.read_line().await.unwrap().as_deref(),
        Some(notification.as_slice())
    );
    assert!(!overflow.load(Ordering::Acquire));
    assert!(
        tokio::time::timeout(std::time::Duration::from_millis(20), peer.read_line())
            .await
            .is_err()
    );
}

#[tokio::test]
async fn twenty_mib_frame_is_accepted_and_oversize_sets_flag() {
    for (size, oversized) in [(20 * 1024 * 1024, false), (MAX_CODEX_FRAME_BYTES + 1, true)] {
        let (mut writer, reader) = tokio::io::duplex(64 * 1024);
        let overflow = Arc::new(AtomicBool::new(false));
        let filter =
            CodexIngressFilterTransport::from_streams(reader, tokio::io::sink(), overflow.clone());
        let writer_task = tokio::spawn(async move {
            let mut line = b"{\"method\":\"event\",\"params\":{\"data\":\"".to_vec();
            line.resize(size, b'x');
            line.extend_from_slice(b"\"}}\n");
            let _ = writer.write_all(&line).await;
        });
        let result = filter.read_line().await;
        if oversized {
            assert_eq!(result.unwrap_err().kind(), std::io::ErrorKind::InvalidData);
            assert!(overflow.load(Ordering::Acquire));
        } else {
            assert!(result.unwrap().unwrap().len() >= size);
            assert!(!overflow.load(Ordering::Acquire));
        }
        drop(filter);
        writer_task.await.unwrap();
    }
}

#[test]
fn translation_defaults_and_rejections() {
    use noko_ai_agents::{
        core::{EnvMap, PermissionMode},
        driver::codex::translate::translate,
    };
    let env = EnvMap::new();
    let argv = [
        "-c".into(),
        "model_reasoning_effort=high".into(),
        "--ignore-rules".into(),
    ];
    let translated = translate(&argv, false, PermissionMode::None, &env).unwrap();
    assert_eq!(translated.turn.effort.as_deref(), Some("high"));
    assert_eq!(translated.thread.approval_policy.as_deref(), Some("never"));
    assert!(translated.private_home);
    let auto = translate(&["--full-auto".into()], false, PermissionMode::Ask, &env).unwrap();
    assert_eq!(auto.thread.sandbox.as_deref(), Some("workspace-write"));
    assert!(translate(&["--ephemeral".into()], true, PermissionMode::Ask, &env).is_err());
    let err = translate(
        &["--unknown=secret-value".into()],
        false,
        PermissionMode::Ask,
        &env,
    )
    .unwrap_err()
    .to_string();
    assert!(err.contains("--unknown"));
    assert!(!err.contains("secret-value"));
    let err = translate(
        &["secret-positional".into()],
        false,
        PermissionMode::Ask,
        &env,
    )
    .unwrap_err()
    .to_string();
    assert!(!err.contains("secret-positional"));
}

#[test]
fn translation_no_value_switches_reject_inline_values() {
    use noko_ai_agents::{
        core::{EnvMap, PermissionMode},
        driver::codex::translate::translate,
    };
    let env = EnvMap::new();
    for flag in [
        "--strict-config",
        "--full-auto",
        "--dangerously-bypass-approvals-and-sandbox",
        "--ignore-user-config",
        "--ignore-rules",
        "--ephemeral",
        "--skip-git-repo-check",
        "--json",
    ] {
        assert!(translate(&[flag.into()], false, PermissionMode::Ask, &env).is_ok());
        let error = translate(
            &[format!("{flag}=secret-value")],
            false,
            PermissionMode::Ask,
            &env,
        )
        .unwrap_err()
        .to_string();
        assert!(error.contains(flag));
        assert!(!error.contains("secret-value"));
    }
}

#[cfg(unix)]
#[test]
fn descriptor_checks_fail_closed_on_acl_and_probe_error() {
    use noko_ai_agents::{
        driver::codex::home::{
            validate_auth_file, validate_private_directory, validate_staging_parent,
        },
        executor::AclProbe,
    };
    use std::{
        fs::OpenOptions,
        os::{fd::BorrowedFd, unix::fs::PermissionsExt},
    };
    struct Probe(u8);
    impl AclProbe for Probe {
        fn has_extended_acl(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
            match self.0 {
                0 => Ok(false),
                1 => Ok(true),
                _ => Err(noko_fsafe::FsafeError::InvalidPath),
            }
        }
        fn staging_parent_acl_safe(
            &self,
            _: BorrowedFd<'_>,
        ) -> Result<bool, noko_fsafe::FsafeError> {
            match self.0 {
                0 => Ok(true),
                1 => Ok(false),
                _ => Err(noko_fsafe::FsafeError::InvalidPath),
            }
        }
    }
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let directory = std::fs::File::open(dir.path()).unwrap();
    let path = dir.path().join("auth.json");
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create_new(true)
        .open(&path)
        .unwrap();
    file.set_permissions(std::fs::Permissions::from_mode(0o600))
        .unwrap();
    assert!(validate_staging_parent(&directory, &Probe(0)).is_ok());
    assert!(validate_private_directory(&directory, &Probe(0)).is_ok());
    assert!(validate_auth_file(&file, &Probe(0), true).is_ok());
    for kind in [1, 2] {
        assert!(validate_staging_parent(&directory, &Probe(kind)).is_err());
        assert!(validate_private_directory(&directory, &Probe(kind)).is_err());
        assert!(validate_auth_file(&file, &Probe(kind), true).is_err());
    }
    file.set_permissions(std::fs::Permissions::from_mode(0o644))
        .unwrap();
    assert!(validate_auth_file(&file, &Probe(0), true).is_err());
}

#[cfg(unix)]
#[test]
fn credential_candidate_validates_before_reading() {
    use noko_ai_agents::{driver::codex::homeauth::read_candidate, executor::AclProbe};
    use std::{
        os::{fd::BorrowedFd, unix::fs::PermissionsExt},
        sync::atomic::AtomicUsize,
    };
    struct Probe(bool, AtomicUsize);
    impl AclProbe for Probe {
        fn has_extended_acl(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
            self.1.fetch_add(1, Ordering::SeqCst);
            if self.0 {
                Ok(false)
            } else {
                Err(noko_fsafe::FsafeError::InvalidPath)
            }
        }
        fn staging_parent_acl_safe(
            &self,
            _: BorrowedFd<'_>,
        ) -> Result<bool, noko_fsafe::FsafeError> {
            Ok(true)
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("auth.json");
    std::fs::write(&path, br#"{"token":"value"}"#).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let good = Probe(true, AtomicUsize::new(0));
    use std::io::{Seek, SeekFrom};
    let mut source = std::fs::File::open(&path).unwrap();
    source.seek(SeekFrom::End(0)).unwrap();
    let candidate = read_candidate(source.into(), &good).unwrap();
    assert_eq!(candidate.bytes(), br#"{"token":"value"}"#);
    assert_eq!(good.1.load(Ordering::SeqCst), 1);
    let bad = Probe(false, AtomicUsize::new(0));
    assert!(read_candidate(std::fs::File::open(&path).unwrap().into(), &bad).is_err());
    std::fs::write(&path, b"{}").unwrap();
    assert!(read_candidate(std::fs::File::open(&path).unwrap().into(), &good).is_err());
}

#[cfg(unix)]
proptest::proptest! {
    #[test]
    fn digest_rules_preserve_refreshes(b in proptest::array::uniform32(proptest::prelude::any::<u8>()), r in proptest::array::uniform32(proptest::prelude::any::<u8>()), e in proptest::array::uniform32(proptest::prelude::any::<u8>())) {
        use noko_ai_agents::driver::codex::homeauth::{decide_digest, DigestDecision};
        proptest::prop_assert_eq!(decide_digest(b, b, e), DigestDecision::NoWrite);
        if r != b {
            proptest::prop_assert_eq!(decide_digest(b, r, b), DigestDecision::Publish);
            proptest::prop_assert_eq!(decide_digest(b, r, r), DigestDecision::ConfirmDurability);
            if e != b && e != r {
                proptest::prop_assert_eq!(decide_digest(b, r, e), DigestDecision::Conflict);
            }
        }
    }
}

#[test]
fn approvals_never_accept_cancelled_unknown_or_none() {
    use noko_ai_agents::{
        core::{PermissionDecision, PermissionMode, PermissionOption, PermissionOptionKind},
        driver::codex::approvals::approval_response,
    };
    let options = vec![PermissionOption {
        id: "allow".into(),
        name: "Allow".into(),
        kind: PermissionOptionKind::AllowOnce,
    }];
    let method = "item/commandExecution/requestApproval";
    let allow = PermissionDecision::Selected("allow".into());
    let unknown = PermissionDecision::Selected("unknown".into());
    for (mode, decision, cancelled) in [
        (PermissionMode::Ask, &allow, true),
        (PermissionMode::None, &allow, false),
        (PermissionMode::Ask, &unknown, false),
        (PermissionMode::Ask, &PermissionDecision::Cancelled, false),
    ] {
        assert_eq!(
            approval_response(method, mode, &options, decision, cancelled).unwrap()["decision"],
            "denied"
        );
    }
    assert_eq!(
        approval_response(method, PermissionMode::Ask, &options, &allow, false).unwrap()["decision"],
        "accept"
    );
    assert!(approval_response("unknown", PermissionMode::Ask, &options, &allow, false).is_none());
}

#[test]
fn translation_maps_supported_flags_and_schema() {
    use noko_ai_agents::{
        core::{EnvMap, PermissionMode},
        driver::codex::translate::translate,
    };
    let env = EnvMap::new();
    for flag in ["-c", "--config"] {
        let result = translate(
            &[flag.into(), "model_reasoning_effort=high".into()],
            false,
            PermissionMode::Ask,
            &env,
        )
        .unwrap();
        assert_eq!(result.turn.effort.as_deref(), Some("high"));
        assert!(
            translate(
                &[flag.into(), "approval_policy=on-failure".into()],
                false,
                PermissionMode::Ask,
                &env
            )
            .is_err()
        );
    }
    for flag in ["--enable", "--disable", "-p", "--profile"] {
        let result = translate(
            &[flag.into(), "setting".into()],
            false,
            PermissionMode::Ask,
            &env,
        )
        .unwrap();
        assert_eq!(result.launch_args, [flag, "setting"]);
    }
    for flag in ["-s", "--sandbox"] {
        assert_eq!(
            translate(
                &[flag.into(), "read-only".into()],
                false,
                PermissionMode::Ask,
                &env
            )
            .unwrap()
            .thread
            .sandbox
            .as_deref(),
            Some("read-only")
        );
    }
    for flag in ["-a", "--ask-for-approval"] {
        assert_eq!(
            translate(
                &[flag.into(), "on-request".into()],
                false,
                PermissionMode::Ask,
                &env
            )
            .unwrap()
            .thread
            .approval_policy
            .as_deref(),
            Some("on-request")
        );
        assert!(
            translate(
                &[flag.into(), "on-failure".into()],
                false,
                PermissionMode::Ask,
                &env
            )
            .is_err()
        );
    }
    for flag in ["-i", "--image"] {
        assert_eq!(
            translate(
                &[flag.into(), "image.png".into()],
                false,
                PermissionMode::Ask,
                &env
            )
            .unwrap()
            .turn
            .images,
            [std::path::PathBuf::from("image.png")]
        );
    }
    for flag in ["-m", "--model"] {
        assert_eq!(
            translate(
                &[flag.into(), "model".into()],
                false,
                PermissionMode::Ask,
                &env
            )
            .unwrap()
            .thread
            .model
            .as_deref(),
            Some("model")
        );
    }
    for flag in ["-C", "--cd"] {
        assert_eq!(
            translate(
                &[flag.into(), "/work".into()],
                false,
                PermissionMode::Ask,
                &env
            )
            .unwrap()
            .thread
            .cwd
            .as_deref(),
            Some("/work")
        );
    }
    for flag in ["--ignore-user-config", "--ignore-rules"] {
        assert!(
            translate(&[flag.into()], false, PermissionMode::Ask, &env)
                .unwrap()
                .private_home
        );
    }
    let bypass = translate(
        &["--dangerously-bypass-approvals-and-sandbox".into()],
        false,
        PermissionMode::Ask,
        &env,
    )
    .unwrap();
    assert_eq!(bypass.thread.sandbox.as_deref(), Some("danger-full-access"));
    assert_eq!(bypass.thread.approval_policy.as_deref(), Some("never"));
    let ephemeral = translate(&["--ephemeral".into()], false, PermissionMode::Ask, &env).unwrap();
    assert!(ephemeral.ephemeral && ephemeral.thread.ephemeral);
    let noop = translate(
        &[
            "--skip-git-repo-check".into(),
            "--json".into(),
            "--color".into(),
            "never".into(),
        ],
        false,
        PermissionMode::Ask,
        &env,
    )
    .unwrap();
    assert!(noop.launch_args.is_empty());
    let strict = translate(
        &["--strict-config".into()],
        false,
        PermissionMode::Ask,
        &env,
    )
    .unwrap();
    assert_eq!(strict.launch_args, ["--strict-config"]);
    let dir = tempfile::tempdir().unwrap();
    let schema = dir.path().join("schema.json");
    std::fs::write(&schema, br#"{"type":"object"}"#).unwrap();
    let args = vec![
        "--output-schema".into(),
        schema.to_string_lossy().into_owned(),
    ];
    assert_eq!(
        translate(&args, false, PermissionMode::Ask, &env)
            .unwrap()
            .turn
            .output_schema
            .unwrap()["type"],
        "object"
    );
    std::fs::write(&schema, b"[]").unwrap();
    assert!(translate(&args, false, PermissionMode::Ask, &env).is_err());
}

proptest::proptest! {
    #[test]
    fn translation_value_forms_agree_and_unknown_values_are_redacted(value in "[a-zA-Z0-9]{1,32}") {
        use noko_ai_agents::{core::{EnvMap, PermissionMode}, driver::codex::translate::translate};
        let env = EnvMap::new();
        for flag in ["--enable", "--disable", "--profile", "--sandbox", "--ask-for-approval", "--image", "--model", "--cd", "--color"] {
            let separate = translate(&[flag.into(), value.clone()], false, PermissionMode::Ask, &env).unwrap();
            let inline = translate(&[format!("{flag}={value}")], false, PermissionMode::Ask, &env).unwrap();
            proptest::prop_assert_eq!(separate, inline);
        }
        let secret = format!("secret-marker-{value}");
        let unknown = translate(&[format!("--unknown={secret}")], false, PermissionMode::Ask, &env).unwrap_err().to_string();
        proptest::prop_assert!(!unknown.contains(&secret));
        let positional = translate(std::slice::from_ref(&secret), false, PermissionMode::Ask, &env).unwrap_err().to_string();
        proptest::prop_assert!(!positional.contains(&secret));
    }
}
