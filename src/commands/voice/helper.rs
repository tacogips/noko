//! Validated AVFoundation capture helper adapter.
use noko_app_core::voice::CaptureSource;
use noko_procrun::{CommandSpec, InteractiveChild, ProcessRunner, SystemProcessRunner};
use std::{
    io,
    path::{Path, PathBuf},
    time::Duration,
};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio_util::sync::CancellationToken;

fn invalid(message: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message.into())
}
fn process_error(error: impl std::fmt::Display) -> io::Error {
    io::Error::other(error.to_string())
}

pub(super) fn discover(executable: &Path) -> io::Result<PathBuf> {
    let dir = executable
        .parent()
        .ok_or_else(|| invalid("executable has no parent directory"))?;
    for path in [
        dir.join("../libexec/noko/noko-voice-capture"),
        dir.join("noko-voice-capture"),
    ] {
        if path.exists() {
            verify(&path)?;
            return Ok(path);
        }
    }
    Err(io::Error::new(
        io::ErrorKind::NotFound,
        "signed voice capture helper is unavailable",
    ))
}

pub(super) fn verify(path: &Path) -> io::Result<()> {
    use std::os::unix::fs::MetadataExt;
    for candidate in [
        path.to_path_buf(),
        PathBuf::from(format!("{}.sha256", path.display())),
    ] {
        let metadata = std::fs::symlink_metadata(&candidate)?;
        if !metadata.is_file()
            || metadata.mode() & 0o022 != 0
            || ![0, noko_fsafe::current_euid()].contains(&metadata.uid())
        {
            return Err(invalid(
                "voice helper or digest has unsafe ownership or permissions",
            ));
        }
    }
    let expected = std::fs::read_to_string(format!("{}.sha256", path.display()))?;
    let content = std::fs::read(path)?;
    let digest = ring::digest::digest(&ring::digest::SHA256, &content);
    let actual: String = digest
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    if expected.split_whitespace().next() != Some(actual.as_str()) {
        return Err(invalid("voice helper digest mismatch"));
    }
    Ok(())
}

fn command(path: &Path, operation: &str) -> CommandSpec {
    let mut spec = CommandSpec::new(path);
    spec.inherit_env = false;
    spec.args.push(operation.to_owned());
    spec
}

pub(super) async fn devices(path: &Path, cancel: CancellationToken) -> io::Result<String> {
    let result = SystemProcessRunner
        .run(command(path, "devices"), cancel)
        .await
        .map_err(process_error)?;
    if result.exit_code != 0 {
        return Err(process_error(String::from_utf8_lossy(&result.stderr)));
    }
    let parsed: serde_json::Value =
        serde_json::from_slice(&result.stdout).map_err(process_error)?;
    if !parsed.is_array() {
        return Err(invalid("invalid voice device list"));
    }
    let devices = parsed
        .as_array()
        .ok_or_else(|| invalid("invalid voice device list"))?;
    let mut lines = Vec::with_capacity(devices.len());
    for device in devices {
        let uid = device
            .get("uid")
            .and_then(|v| v.as_str())
            .ok_or_else(|| invalid("invalid voice device uid"))?;
        let name = device
            .get("name")
            .and_then(|v| v.as_str())
            .ok_or_else(|| invalid("invalid voice device name"))?;
        let default = device
            .get("default")
            .and_then(|v| v.as_bool())
            .ok_or_else(|| invalid("invalid voice device default"))?;
        let mut value = serde_json::json!({"uid":uid,"name":name,"isDefault":default});
        value.sort_all_objects();
        lines.push(value.to_string());
    }
    Ok(lines.join("\n"))
}

pub(super) struct HelperCapture {
    child: InteractiveChild,
    stdout: BufReader<tokio::process::ChildStdout>,
    runtime: tokio::runtime::Handle,
    cancel: CancellationToken,
    pending: Vec<i16>,
    stderr: Option<tokio::task::JoinHandle<Vec<u8>>>,
}
impl HelperCapture {
    pub(super) fn start(
        path: &Path,
        device: Option<&str>,
        processing: Option<bool>,
        cancel: CancellationToken,
    ) -> io::Result<Self> {
        let mut spec = command(path, "capture");
        if let Some(device) = device {
            spec.args.extend(["--device".into(), device.into()]);
        }
        if let Some(processing) = processing {
            spec.args
                .extend(["--voice-processing".into(), processing.to_string()]);
        }
        let mut child = SystemProcessRunner
            .spawn_interactive(spec)
            .map_err(process_error)?;
        let mut stdout = child
            .take_stdout()
            .ok_or_else(|| invalid("voice helper stdout unavailable"))?;
        let runtime = tokio::runtime::Handle::current();
        let stderr = child.take_stderr().map(|mut stderr| {
            runtime.spawn(async move {
                let mut kept = Vec::new();
                let mut buf = [0_u8; 1024];
                while let Ok(n) = stderr.read(&mut buf).await {
                    if n == 0 {
                        break;
                    }
                    let keep = n.min(8192_usize.saturating_sub(kept.len()));
                    kept.extend_from_slice(&buf[..keep]);
                }
                kept
            })
        });
        let mut header = String::new();
        let header_result = runtime.block_on(async { let mut limited = (&mut stdout).take(4096); tokio::select! { r = limited.read_line(&mut header) => r, _ = cancel.cancelled() => Err(io::Error::new(io::ErrorKind::Interrupted, "capture cancelled")) } });
        let validation = header_result.and_then(|_| {
            let value: serde_json::Value = serde_json::from_str(&header).map_err(process_error)?;
            if value["protocol"] != 1
                || value["sampleRate"] != 16000
                || value["channels"] != 1
                || value["format"] != "s16le"
            {
                return Err(invalid("unsupported voice helper protocol or audio format"));
            }
            Ok(())
        });
        if let Err(error) = validation {
            let _ = runtime.block_on(child.shutdown(Duration::from_secs(2)));
            if let Some(stderr) = stderr
                && let Ok(stderr) = runtime.block_on(stderr)
            {
                let text = String::from_utf8_lossy(&stderr);
                let message = text.trim();
                if !message.is_empty() {
                    return Err(io::Error::new(error.kind(), format!("{error}: {message}")));
                }
            }
            return Err(error);
        }
        Ok(Self {
            child,
            stdout,
            runtime,
            cancel,
            pending: Vec::new(),
            stderr,
        })
    }
    pub(super) fn shutdown(&mut self) -> io::Result<()> {
        let result = self
            .runtime
            .block_on(self.child.shutdown(Duration::from_secs(2)))
            .map_err(process_error);
        if let Some(stderr) = self.stderr.take() {
            let _ = self.runtime.block_on(stderr);
        }
        result
    }
}
impl CaptureSource for HelperCapture {
    fn devices(&self) -> io::Result<Vec<String>> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "use devices operation",
        ))
    }
    fn read(&mut self, samples: &mut [i16]) -> io::Result<usize> {
        if self.pending.is_empty() {
            let mut length = [0_u8; 4];
            let first = self.runtime.block_on(async { tokio::select! { r = self.stdout.read(&mut length[..1]) => r.map(Some), _ = self.cancel.cancelled() => Ok(None) } })?;
            match first {
                None => return Ok(0),
                Some(0) => {
                    let status = self
                        .runtime
                        .block_on(self.child.wait_for_exit())
                        .map_err(process_error)?;
                    let stderr = self
                        .stderr
                        .take()
                        .and_then(|task| self.runtime.block_on(task).ok())
                        .unwrap_or_default();
                    if !status.success() {
                        return Err(process_error(String::from_utf8_lossy(&stderr)));
                    }
                    return Ok(0);
                }
                Some(_) => {}
            }
            let read = self.runtime.block_on(async { tokio::select! { r = self.stdout.read_exact(&mut length[1..]) => r.map(Some), _ = self.cancel.cancelled() => Ok(None) } })?;
            if read.is_none() {
                return Ok(0);
            }
            let size = u32::from_le_bytes(length) as usize;
            if size == 0 || size > 1_048_576 || !size.is_multiple_of(2) {
                return Err(invalid("invalid voice frame length"));
            }
            let mut frame = vec![0; size];
            let read = self.runtime.block_on(async { tokio::select! { r = self.stdout.read_exact(&mut frame) => r.map(Some), _ = self.cancel.cancelled() => Ok(None) } })?;
            if read.is_none() {
                return Ok(0);
            }
            self.pending.extend(
                frame
                    .as_chunks::<2>()
                    .0
                    .iter()
                    .map(|b| i16::from_le_bytes([b[0], b[1]])),
            );
        }
        let n = samples.len().min(self.pending.len());
        samples[..n].copy_from_slice(&self.pending[..n]);
        self.pending.drain(..n);
        Ok(n)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn fixture(dir: &Path) -> PathBuf {
        let path = dir.join("noko-voice-capture");
        std::fs::copy(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/tests/fixtures/voice/fake-helper.sh"
            ),
            &path,
        )
        .unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        let digest = ring::digest::digest(&ring::digest::SHA256, &std::fs::read(&path).unwrap());
        let hex: String = digest.as_ref().iter().map(|b| format!("{b:02x}")).collect();
        std::fs::write(format!("{}.sha256", path.display()), hex).unwrap();
        path
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn commands_voice_helper_capture_and_devices() {
        let dir = tempfile::tempdir().unwrap();
        let path = fixture(dir.path());
        verify(&path).unwrap();
        let devices = devices(&path, CancellationToken::new()).await.unwrap();
        let device: serde_json::Value = serde_json::from_str(&devices).unwrap();
        assert_eq!(device["uid"], "test-mic");
        assert_eq!(device["isDefault"], true);
        let inbox_path = dir.path().canonicalize().unwrap().join("inbox");
        let copy = inbox_path.clone();
        tokio::task::spawn_blocking(move || {
            let cancel = CancellationToken::new();
            let mut source = HelperCapture::start(&path, Some("test-mic"), None, cancel).unwrap();
            let inbox = noko_app_core::voice::Inbox::new(
                &copy,
                noko_app_core::voice::Retention {
                    max_count: 10,
                    max_age: Duration::from_secs(600),
                },
            );
            let mut vad =
                noko_app_core::voice::Vad::new(noko_app_core::voice::VadConfig::default());
            let count = noko_app_core::voice::listen(
                &mut source,
                &mut vad,
                &inbox,
                || false,
                || ("voice-test.wav".to_string(), std::time::SystemTime::now()),
            )
            .unwrap();
            assert_eq!(count, 1);
            source.shutdown().unwrap();
        })
        .await
        .unwrap();
        let wave = std::fs::read(inbox_path.join("voice-test.wav")).unwrap();
        assert_eq!(&wave[..4], b"RIFF");
        assert_eq!(&wave[8..12], b"WAVE");
    }

    #[test]
    fn commands_voice_helper_rejects_bad_digest() {
        let dir = tempfile::tempdir().unwrap();
        let path = fixture(dir.path());
        std::fs::write(format!("{}.sha256", path.display()), "bad").unwrap();
        assert!(verify(&path).unwrap_err().to_string().contains("digest"));
    }

    #[test]
    fn commands_voice_helper_discovery_prefers_libexec() {
        let dir = tempfile::tempdir().unwrap();
        let bin = dir.path().join("bin");
        let libexec = dir.path().join("libexec/noko");
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::create_dir_all(&libexec).unwrap();
        let fallback = fixture(&bin);
        let preferred = fixture(&libexec);
        assert_eq!(
            discover(&bin.join("noko")).unwrap().canonicalize().unwrap(),
            preferred.canonicalize().unwrap()
        );
        std::fs::remove_file(preferred).unwrap();
        assert_eq!(discover(&bin.join("noko")).unwrap(), fallback);
    }

    #[test]
    fn commands_voice_helper_rejects_writable_helper_and_digest() {
        let dir = tempfile::tempdir().unwrap();
        let path = fixture(dir.path());
        let digest = PathBuf::from(format!("{}.sha256", path.display()));
        for candidate in [&path, &digest] {
            for mode in [0o664, 0o646] {
                std::fs::set_permissions(candidate, std::fs::Permissions::from_mode(mode)).unwrap();
                assert!(
                    verify(&path)
                        .unwrap_err()
                        .to_string()
                        .contains("permissions")
                );
            }
            std::fs::set_permissions(candidate, std::fs::Permissions::from_mode(0o644)).unwrap();
        }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn commands_voice_helper_rejects_protocol_mismatch() {
        let dir = tempfile::tempdir().unwrap();
        let path = fixture(dir.path());
        let script = std::fs::read_to_string(&path)
            .unwrap()
            .replace("\"protocol\":1", "\"protocol\":2");
        std::fs::write(&path, script).unwrap();
        tokio::task::spawn_blocking(move || {
            let error =
                match HelperCapture::start(&path, Some("test-mic"), None, CancellationToken::new())
                {
                    Ok(_) => panic!("unsupported protocol accepted"),
                    Err(error) => error,
                };
            assert!(error.to_string().contains("protocol"));
        })
        .await
        .unwrap();
    }
}
