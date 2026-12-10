#![forbid(unsafe_code)]
use base64::{Engine as _, engine::general_purpose::STANDARD};
use noko_plugin_resend_core::{
    auth::{EnvMap, resolve_key},
    redact::stdout_json,
    webhook::verify_headers,
};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use std::{
    future::Future,
    path::PathBuf,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

struct FakeRunner(AtomicUsize);
impl ProcessRunner for FakeRunner {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        self.0.fetch_add(1, Ordering::SeqCst);
        assert_eq!(spec.args, ["get", "RESEND_API_KEY", "--reveal", "--force"]);
        Box::pin(async {
            Ok(RunResult {
                stdout: b"kinko-secret".to_vec(),
                ..RunResult::default()
            })
        })
    }
}
#[tokio::test]
async fn kinko_is_only_used_as_a_fallback() {
    let runner = Arc::new(FakeRunner(AtomicUsize::new(0)));
    let client = noko_kinko::KinkoClient::new(PathBuf::from("/test/kinko"), runner.clone());
    let mut env = EnvMap::new();
    env.insert("RESEND_API_KEY".into(), "env-secret".into());
    let cancel = CancellationToken::new();
    assert_eq!(
        resolve_key(
            Some("explicit-secret"),
            &env,
            None,
            false,
            Some(&client),
            cancel.clone()
        )
        .await
        .unwrap()
        .expose(),
        "explicit-secret"
    );
    assert_eq!(
        resolve_key(None, &env, None, false, Some(&client), cancel.clone())
            .await
            .unwrap()
            .expose(),
        "env-secret"
    );
    assert_eq!(runner.0.load(Ordering::SeqCst), 0);
    assert_eq!(
        resolve_key(
            None,
            &EnvMap::new(),
            None,
            false,
            Some(&client),
            cancel.clone()
        )
        .await
        .unwrap()
        .expose(),
        "kinko-secret"
    );
    assert_eq!(runner.0.load(Ordering::SeqCst), 1);
    assert!(
        resolve_key(None, &EnvMap::new(), None, true, Some(&client), cancel)
            .await
            .is_err()
    );
    assert_eq!(runner.0.load(Ordering::SeqCst), 1);
}
#[test]
fn both_webhook_header_dialects_verify_and_enforce_tolerance() {
    let key = b"key bytes";
    let secret = format!("whsec_{}", STANDARD.encode(key));
    let signature = STANDARD.encode(
        ring::hmac::sign(
            &ring::hmac::Key::new(ring::hmac::HMAC_SHA256, key),
            b"id.1000.body",
        )
        .as_ref(),
    );
    for prefix in ["svix", "webhook"] {
        let mut headers = http::HeaderMap::new();
        for (name, value) in [
            ("id", "id".to_owned()),
            ("timestamp", "1000".to_owned()),
            ("signature", format!("v1,YmFk v1,{signature}")),
        ] {
            headers.insert(
                http::header::HeaderName::from_bytes(format!("{prefix}-{name}").as_bytes())
                    .unwrap(),
                value.parse().unwrap(),
            );
        }
        assert!(verify_headers(&secret, &headers, b"body", 1300));
        assert!(!verify_headers(&secret, &headers, b"body", 1301));
        assert!(!verify_headers(&secret, &headers, b"altered", 1000));
    }
}
#[test]
fn encoded_input_key_is_never_emitted_as_an_issued_token() {
    let output = stdout_json(
        r#"{"token":"custom%2Fsecret"}"#,
        Some("custom/secret"),
        "api-keys create",
        true,
        false,
    )
    .unwrap();
    assert!(!output.contains("custom"));
}
