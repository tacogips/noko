use noko_kinko::{KinkoClient, KinkoError};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult, TerminationProfile};
use std::{
    future::Future,
    path::PathBuf,
    pin::Pin,
    sync::{Arc, Mutex},
};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Mock {
    calls: Mutex<Vec<CommandSpec>>,
    result: Mutex<Option<Result<RunResult, ProcrunError>>>,
}
impl ProcessRunner for Mock {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        self.calls.lock().unwrap().push(spec);
        let result = self
            .result
            .lock()
            .unwrap()
            .take()
            .unwrap_or_else(|| Ok(RunResult::default()));
        Box::pin(async move { result })
    }
}
fn client(mock: &Arc<Mock>) -> KinkoClient {
    KinkoClient::new(PathBuf::from("/kinko"), mock.clone())
}
fn token() -> CancellationToken {
    CancellationToken::new()
}
fn response(code: i32, stderr: &str) -> Arc<Mock> {
    Arc::new(Mock {
        result: Mutex::new(Some(Ok(RunResult {
            exit_code: code,
            stderr: stderr.as_bytes().to_vec(),
            ..Default::default()
        }))),
        ..Default::default()
    })
}
#[tokio::test]
async fn validation_never_spawns() {
    let mock = Arc::new(Mock::default());
    let c = client(&mock);
    for key in [
        "", "-flag", "--all", "A=B", "a b", "a\nb", "a\0b", "a\u{7f}",
    ] {
        assert!(matches!(
            c.get(key, token()).await,
            Err(KinkoError::InvalidKey)
        ));
        assert!(matches!(
            c.set_key(key, "v", token()).await,
            Err(KinkoError::InvalidKey)
        ));
        assert!(matches!(
            c.set("/x", key, "v", token()).await,
            Err(KinkoError::InvalidKey)
        ));
        assert!(matches!(
            c.delete(key, token()).await,
            Err(KinkoError::InvalidKey)
        ));
    }
    for value in ["", "a\nb", "a\rb", "a\0b"] {
        assert!(matches!(
            c.set_key("KEY", value, token()).await,
            Err(KinkoError::InvalidValue)
        ));
        assert!(matches!(
            c.set("/x", "KEY", value, token()).await,
            Err(KinkoError::InvalidValue)
        ));
    }
    for scope in ["-x", "a\nb", "a\0b"] {
        assert!(c.set(scope, "KEY", "v", token()).await.is_err());
    }
    assert!(mock.calls.lock().unwrap().is_empty());
    let relative = KinkoClient::new("kinko".into(), mock.clone());
    assert!(matches!(
        relative.get("KEY", token()).await,
        Err(KinkoError::NotInstalled)
    ));
    assert!(mock.calls.lock().unwrap().is_empty());
}
#[tokio::test]
async fn stdin_and_arguments() {
    let mock = Arc::new(Mock::default());
    let c = client(&mock);
    c.set_key("wrike.oauth", "super-secret-token-123", token())
        .await
        .unwrap();
    c.set("/home/user", "KEY", "super-secret-token-123", token())
        .await
        .unwrap();
    c.delete("KEY", token()).await.unwrap();
    let calls = mock.calls.lock().unwrap();
    assert_eq!(calls[0].args, ["set-key", "wrike.oauth", "--confirm=false"]);
    assert_eq!(
        calls[0].stdin.as_deref(),
        Some(&b"super-secret-token-123"[..])
    );
    assert_eq!(calls[1].args, ["set", "--force", "--path", "/home/user"]);
    assert_eq!(
        calls[1].stdin.as_deref(),
        Some(&b"KEY=super-secret-token-123\n"[..])
    );
    assert!(calls.iter().all(|c| {
        c.args
            .iter()
            .all(|s| !s.contains("super-secret-token-123") && s != "--all")
    }));
    assert!(calls.iter().all(|c| c.deadline.is_some()
        && c.output_limit == Some(1 << 20)
        && c.termination == TerminationProfile::TerminateGroup));
}
#[tokio::test]
async fn classifications_and_controls() {
    for (op, code, msg, expected) in [
        ("get", 1, "secret not found\n", "notfound"),
        ("delete", 1, " \tsecret not found\r\n", "notfound"),
        ("set", 1, "secret not found", "failed"),
        ("get", 2, "secret not found", "failed"),
        ("get", 1, "locked\n", "locked"),
        ("set", 1, "locked", "locked"),
        ("set", 12, "Vault mutation in progress.", "locked"),
        ("set", 13, "Vault mutation in progress.", "failed"),
        ("delete", 13, "Failed to load vault.", "unavailable"),
        ("delete", 1, "Failed to load vault.", "failed"),
        ("delete", 10, "password verification failed", "permission"),
        ("get", 1, "the vault is locked", "failed"),
        ("get", 1, "Locked", "failed"),
        ("get", 1, "warning\nlocked", "failed"),
    ] {
        let m = response(code, msg);
        let c = client(&m);
        let result = match op {
            "get" => c.get("KEY", token()).await.map(|_| ()),
            "delete" => c.delete("KEY", token()).await,
            _ => c.set_key("KEY", "v", token()).await,
        };
        let kind = match result.unwrap_err() {
            KinkoError::NotFound => "notfound",
            KinkoError::Locked => "locked",
            KinkoError::Unavailable(_) => "unavailable",
            KinkoError::PermissionDenied => "permission",
            KinkoError::CommandFailed { .. } => "failed",
            other => panic!("{other:?}"),
        };
        assert_eq!(kind, expected, "{op} {code} {msg}");
    }
    let m = response(0, "locked");
    assert!(client(&m).set_key("KEY", "v", token()).await.is_ok());
}
#[tokio::test]
async fn output_and_redaction() {
    for secret in ["super-secret-token-123", "x", "  "] {
        let m = response(2, &format!("error near {secret}"));
        let err = client(&m)
            .set_key("KEY", secret, token())
            .await
            .unwrap_err();
        if let KinkoError::CommandFailed { stderr, .. } = err {
            assert!(!stderr.contains(secret));
            assert!(stderr.contains("[REDACTED]"));
        } else {
            panic!("unexpected error");
        }
    }
    let m = Arc::new(Mock {
        result: Mutex::new(Some(Ok(RunResult {
            stdout: b" \tsecret-val\r\n".to_vec(),
            ..Default::default()
        }))),
        ..Default::default()
    });
    assert_eq!(client(&m).get("KEY", token()).await.unwrap(), "secret-val");
    let m = Arc::new(Mock {
        result: Mutex::new(Some(Ok(RunResult {
            truncated: true,
            ..Default::default()
        }))),
        ..Default::default()
    });
    assert!(matches!(
        client(&m).get("KEY", token()).await,
        Err(KinkoError::OutputLimitExceeded)
    ));
    for kind in [
        std::io::ErrorKind::NotFound,
        std::io::ErrorKind::PermissionDenied,
    ] {
        let m = Arc::new(Mock {
            result: Mutex::new(Some(Err(ProcrunError::Launch(std::io::Error::from(kind))))),
            ..Default::default()
        });
        let e = client(&m).get("KEY", token()).await.unwrap_err();
        assert!(matches!(
            (kind, e),
            (std::io::ErrorKind::NotFound, KinkoError::NotInstalled)
                | (
                    std::io::ErrorKind::PermissionDenied,
                    KinkoError::PermissionDenied
                )
        ));
    }
}

#[tokio::test]
async fn timeout_overflow_and_configured_redactor() {
    let m = Arc::new(Mock::default());
    let c = client(&m).with_timeout(std::time::Duration::MAX);
    assert!(matches!(
        c.get("KEY", token()).await,
        Err(KinkoError::Process(ProcrunError::InvalidCommand(_)))
    ));
    assert!(m.calls.lock().unwrap().is_empty());
    let m = response(2, "active-secret configured-secret");
    let mut redactor = noko_redact::Redactor::new();
    redactor.register_secret("configured-secret");
    let c = client(&m).with_profile("work").with_redactor(redactor);
    let err = c
        .set_key("KEY", "active-secret", token())
        .await
        .unwrap_err();
    assert!(
        matches!(err, KinkoError::CommandFailed { stderr, .. } if !stderr.contains("active-secret") && !stderr.contains("configured-secret"))
    );
    assert!(
        m.calls.lock().unwrap()[0]
            .args
            .ends_with(&["--profile".into(), "work".into()])
    );
}
