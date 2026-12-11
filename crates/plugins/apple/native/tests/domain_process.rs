#![cfg(target_os = "macos")]

use noko_plugin_apple_core::ErrorCode;
use noko_plugin_apple_native::{
    NativeCapabilities, PhoneActionKind, PlatformCapabilities, ProtectedPathProbe,
};
use noko_plugin_apple_osa::{OsaError, OsaRunner};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use std::{
    future::Future,
    path::Path,
    pin::Pin,
    sync::{Arc, Mutex},
};
use tokio_util::sync::CancellationToken;

struct NoOsa;
impl OsaRunner for NoOsa {
    fn run<'a>(
        &'a self,
        _: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<String, OsaError>> + Send + 'a>> {
        Box::pin(async { panic!("unexpected automation call") })
    }
}
struct Probe;
impl ProtectedPathProbe for Probe {
    fn probe(&self, _: &Path) -> std::io::Result<()> {
        Ok(())
    }
}
struct FakeProcess {
    output: String,
    calls: Mutex<Vec<CommandSpec>>,
}
impl ProcessRunner for FakeProcess {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        self.calls.lock().unwrap().push(spec);
        Box::pin(async move {
            Ok(RunResult {
                stdout: self.output.as_bytes().to_vec(),
                stderr: vec![],
                exit_code: 0,
                signaled: false,
                stdout_retained_bytes: self.output.len() as u64,
                stdout_invalid_utf8: false,
                truncated: false,
                survivors: 0,
            })
        })
    }
}

fn setup(output: &str) -> (PlatformCapabilities, Arc<FakeProcess>) {
    let fake = Arc::new(FakeProcess {
        output: output.into(),
        calls: Mutex::new(Vec::new()),
    });
    let native = PlatformCapabilities::with_runner(Arc::new(NoOsa), None, Arc::new(Probe))
        .with_process_runner(fake.clone());
    (native, fake)
}
#[test]
fn audio_fixture_and_command_limits() {
    let (native, fake) = setup(
        r#"{"SPAudioDataType":[{"_name":"Audio","_items":[{"_name":"Built-in Output"},{"_name":"USB Audio"}]}]}"#,
    );
    let devices = native.audio_devices().unwrap();
    assert_eq!(
        devices.iter().map(|d| d.name.as_str()).collect::<Vec<_>>(),
        ["Built-in Output", "USB Audio"]
    );
    let calls = fake.calls.lock().unwrap();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].args, ["SPAudioDataType", "-json"]);
    assert!(!calls[0].inherit_env);
    assert!(calls[0].deadline.is_some());
    assert!(calls[0].stdout_limit.is_some());
}
#[test]
fn malformed_and_oversized_profiler_output_fails() {
    for output in [
        "invalid".to_owned(),
        format!(r#"{{"SPAudioDataType":[]}}{}"#, " ".repeat(1024 * 1024)),
    ] {
        let (native, _) = setup(&output);
        assert_eq!(
            native.audio_devices().unwrap_err().code(),
            ErrorCode::NativeFailure
        );
    }
}
#[test]
fn phone_validation_precedes_process_dispatch() {
    let (native, fake) = setup("");
    for invalid in ["", "+", "123;open", "12\n34", "--123"] {
        assert_eq!(
            native
                .phone_action(PhoneActionKind::Place, invalid)
                .unwrap_err()
                .code(),
            ErrorCode::NativeFailure
        );
    }
    assert!(fake.calls.lock().unwrap().is_empty());
    assert!(
        native
            .phone_action(PhoneActionKind::Place, "+12345")
            .unwrap()
            .accepted
    );
    let calls = fake.calls.lock().unwrap();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].args, ["tel:+12345"]);
}
