#![forbid(unsafe_code)]

//! Bounded parsers for the capability listings emitted by the media image.
use std::sync::Arc;

const MAX_STDOUT: usize = 256 * 1024;
const MAX_STDERR: usize = 64 * 1024;

fn text<'a>(stdout: &'a [u8], stderr: &[u8]) -> Option<&'a str> {
    if stdout.len() > MAX_STDOUT || stderr.len() > MAX_STDERR {
        return None;
    }
    std::str::from_utf8(stderr).ok()?;
    std::str::from_utf8(stdout).ok()
}

pub(super) fn version_banner(stdout: &[u8], stderr: &[u8], program: &str) -> bool {
    matches!(program, "ffmpeg" | "ffprobe")
        && text(stdout, stderr)
            .and_then(|value| value.lines().next())
            .is_some_and(|line| line.starts_with(&format!("{program} version ")))
}

#[derive(Clone, Copy)]
pub(super) enum Listing {
    Filters,
    Encoders,
    Demuxers,
    Protocols,
}

pub(super) fn listing_contains(stdout: &[u8], stderr: &[u8], listing: Listing) -> bool {
    let Some(output) = text(stdout, stderr) else {
        return false;
    };
    let (required, flag_length): (&[&str], usize) = match listing {
        Listing::Filters => (&["silencedetect", "scale", "fps", "format", "aresample"], 3),
        Listing::Encoders => (&["libmp3lame", "mjpeg", "rawvideo"], 6),
        Listing::Demuxers => {
            return super::ffmpeg::FORMATS
                .split(',')
                .all(|name| demuxer_present(output, name));
        }
        Listing::Protocols => (&["file", "pipe"], 0),
    };
    if matches!(listing, Listing::Protocols) {
        let mut in_inputs = false;
        let mut found = std::collections::HashSet::new();
        for line in output.lines() {
            match line.trim() {
                "Input:" => in_inputs = true,
                "Output:" => in_inputs = false,
                name if in_inputs && required.contains(&name) => {
                    found.insert(name);
                }
                _ => {}
            }
        }
        return required.iter().all(|name| found.contains(name));
    }
    required.iter().all(|name| {
        output.lines().any(|line| {
            let mut fields = line.split_whitespace();
            let Some(flags) = fields.next() else {
                return false;
            };
            let Some(names) = fields.next() else {
                return false;
            };
            let valid_flags = flags.len() == flag_length
                && flags.bytes().all(|b| b.is_ascii_uppercase() || b == b'.');
            valid_flags && names.split(',').any(|candidate| candidate == *name)
        })
    })
}

fn demuxer_present(output: &str, name: &str) -> bool {
    output.lines().any(|line| {
        let mut fields = line.split_whitespace();
        let Some(flags) = fields.next() else {
            return false;
        };
        let Some(names) = fields.next() else {
            return false;
        };
        flags.len() <= 2
            && flags.contains('D')
            && flags.bytes().all(|b| b == b'D' || b == b'E' || b == b'.')
            && names.split(',').any(|candidate| candidate == name)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn version_probe_requires_ffmpeg_banner() {
        assert!(version_banner(b"ffmpeg version 7\n", b"", "ffmpeg"));
        assert!(version_banner(b"ffprobe version 7\n", b"", "ffprobe"));
        assert!(!version_banner(b"banner\nffmpeg version 7", b"", "ffmpeg"));
        assert!(!version_banner(b"ffprobe version 7", b"", "ffmpeg"));
    }
    #[test]
    fn capability_probe_requires_all_filters_encoders_demuxers_protocols() {
        let cases = [
            (
                Listing::Filters,
                "... silencedetect x\n... scale x\n... fps x\n... format x\n... aresample x\n",
            ),
            (
                Listing::Encoders,
                "A..... libmp3lame x\nV..... mjpeg x\nV..... rawvideo x\n",
            ),
            (
                Listing::Demuxers,
                " D wav x\n D mp3 x\n D flac x\n D ogg x\n D mov,mp4 x\n D matroska,webm x\n D aac x\n",
            ),
            (Listing::Protocols, "Input:\n file\n pipe\nOutput:\n http\n"),
        ];
        for (kind, content) in cases {
            assert!(listing_contains(content.as_bytes(), b"", kind));
            assert!(!listing_contains(b"", b"", kind));
        }
        assert!(!listing_contains(
            b"Input:\nfile\nOutput:\npipe\n",
            b"",
            Listing::Protocols
        ));
    }
    #[test]
    fn capability_probe_rejects_oversized_or_malformed_listing() {
        assert!(!listing_contains(
            &vec![b'a'; MAX_STDOUT + 1],
            b"",
            Listing::Filters
        ));
        assert!(!listing_contains(
            b"",
            &vec![b'a'; MAX_STDERR + 1],
            Listing::Filters
        ));
        assert!(!listing_contains(b"\xff", b"", Listing::Filters));
        assert!(!listing_contains(b"", b"\xff", Listing::Filters));
    }
}

// Only retain fixed diagnostic words from untrusted process output. Arbitrary paths,
// credentials and media metadata are replaced rather than exposed in an error.
fn probe_failure(result: &noko_procrun::RunResult) -> noko_session::AdapterError {
    const WORDS: &[&str] = &[
        "error",
        "invalid",
        "input",
        "output",
        "permission",
        "denied",
        "file",
        "directory",
        "not",
        "found",
        "failed",
        "cannot",
        "open",
        "unknown",
        "codec",
        "format",
        "protocol",
        "option",
        "argument",
        "resource",
        "unavailable",
    ];
    let text = String::from_utf8_lossy(&result.stderr[..result.stderr.len().min(512)]);
    let excerpt = text
        .split_whitespace()
        .take(32)
        .map(|word| {
            let normalized = word.trim_matches(|c: char| !c.is_ascii_alphabetic());
            if !normalized.is_empty() && WORDS.contains(&normalized.to_ascii_lowercase().as_str()) {
                normalized.to_ascii_lowercase()
            } else {
                "[redacted]".to_owned()
            }
        })
        .collect::<Vec<_>>()
        .join(" ");
    noko_session::AdapterError(format!(
        "media tool unavailable: exit code {}; stderr: {}",
        result.exit_code, excerpt
    ))
}

fn invalid() -> noko_session::AdapterError {
    noko_session::AdapterError("media tool unavailable".into())
}

#[allow(clippy::too_many_arguments)]
async fn run(
    runner: &Arc<dyn super::container::MediaContainerRunner>,
    program: &std::path::Path,
    args: &[&str],
    input: &(std::path::PathBuf, noko_fsafe::Identity),
    custody: &std::sync::Arc<dyn Send + Sync>,
    deadline: std::time::SystemTime,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<noko_procrun::RunResult, noko_session::AdapterError> {
    if cancel.is_cancelled() || deadline <= std::time::SystemTime::now() {
        return Err(invalid());
    }
    let invocation = noko_sandbox::ToolInvocation {
        program: program.to_owned(),
        args: args.iter().map(|value| (*value).to_owned()).collect(),
        read_only_files: vec![(input.clone(), "/input/media".into())],
        stdout_limit: MAX_STDOUT as u64,
        stderr_limit: MAX_STDERR as u64,
        deadline,
    };
    let result = super::container::run_with_custody(
        runner.clone(),
        invocation,
        cancel.clone(),
        custody.clone(),
    )
    .await
    .map_err(|error| noko_session::AdapterError(format!("media tool unavailable: {error:?}")))?;
    if cancel.is_cancelled()
        || result.exit_code != 0
        || result.signaled
        || result.truncated
        || result.survivors != 0
        || result.stdout.len() > MAX_STDOUT
        || result.stderr.len() > MAX_STDERR
        || std::str::from_utf8(&result.stderr).is_err()
    {
        return Err(probe_failure(&result));
    }
    Ok(result)
}

/// Execute the full capability suite against a caller-owned, immutable WAV.
#[allow(clippy::too_many_arguments)]
pub(super) async fn admit(
    runner: &Arc<dyn super::container::MediaContainerRunner>,
    ffmpeg: &std::path::Path,
    ffprobe: &std::path::Path,
    input: (std::path::PathBuf, noko_fsafe::Identity),
    custody: std::sync::Arc<dyn Send + Sync>,
    deadline: std::time::SystemTime,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<[String; 2], noko_session::AdapterError> {
    let mut versions = Vec::new();
    for (program, name) in [(ffmpeg, "ffmpeg"), (ffprobe, "ffprobe")] {
        let result = run(
            runner,
            program,
            &["-version"],
            &input,
            &custody,
            deadline,
            cancel,
        )
        .await?;
        if !version_banner(&result.stdout, &result.stderr, name) {
            return Err(invalid());
        }
        let line = std::str::from_utf8(&result.stdout)
            .map_err(|_| invalid())?
            .lines()
            .next()
            .ok_or_else(invalid)?;
        if line.len() > 1024 {
            return Err(invalid());
        }
        versions.push(line.to_owned());
    }
    for (arg, kind) in [
        ("-filters", Listing::Filters),
        ("-encoders", Listing::Encoders),
        ("-demuxers", Listing::Demuxers),
        ("-protocols", Listing::Protocols),
    ] {
        let result = run(
            runner,
            ffmpeg,
            &["-hide_banner", arg],
            &input,
            &custody,
            deadline,
            cancel,
        )
        .await?;
        if !listing_contains(&result.stdout, &result.stderr, kind) {
            return Err(invalid());
        }
    }
    let result = run(
        runner,
        ffprobe,
        &[
            "-v",
            "error",
            "-protocol_whitelist",
            "file,pipe",
            "-show_streams",
            "-show_format",
            "-of",
            "json",
            "file:/input/media/input",
        ],
        &input,
        &custody,
        deadline,
        cancel,
    )
    .await?;
    let value: serde_json::Value = serde_json::from_slice(&result.stdout).map_err(|_| invalid())?;
    let audio = value
        .get("streams")
        .and_then(|v| v.as_array())
        .is_some_and(|v| {
            v.iter()
                .any(|stream| stream.get("codec_type").and_then(|v| v.as_str()) == Some("audio"))
        });
    let duration = value
        .pointer("/format/duration")
        .and_then(|v| v.as_str())
        .and_then(|v| v.parse::<f64>().ok());
    if !audio || !duration.is_some_and(|value| value.is_finite() && (0.24..=0.26).contains(&value))
    {
        return Err(invalid());
    }
    let result = run(
        runner,
        ffmpeg,
        &[
            "-nostdin",
            "-hide_banner",
            "-nostats",
            "-protocol_whitelist",
            "file,pipe",
            "-i",
            "file:/input/media/input",
            "-ac",
            "1",
            "-ar",
            "16000",
            "-vn",
            "-codec:a",
            "libmp3lame",
            "-b:a",
            "48k",
            "-f",
            "mp3",
            "pipe:1",
        ],
        &input,
        &custody,
        deadline,
        cancel,
    )
    .await?;
    if !super::valid_magic("mp3", &result.stdout) {
        return Err(invalid());
    }
    versions.try_into().map_err(|_| invalid())
}

#[cfg(test)]
mod suite_tests {
    use super::*;
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    use tokio_util::sync::CancellationToken;

    struct Fake {
        calls: AtomicUsize,
        digest: char,
        inspections: AtomicUsize,
        audio: bool,
        duration: bool,
        failure: Option<(usize, u8)>,
    }
    impl super::super::container::MediaContainerRunner for Fake {
        fn inspect(
            &self,
            _: CancellationToken,
            _: std::time::SystemTime,
        ) -> std::pin::Pin<
            Box<
                dyn std::future::Future<Output = Result<String, noko_sandbox::OciRunError>>
                    + Send
                    + '_,
            >,
        > {
            Box::pin(async {
                self.inspections.fetch_add(1, Ordering::SeqCst);
                Ok(format!("sha256:{}", self.digest.to_string().repeat(64)))
            })
        }
        fn run(
            &self,
            invocation: noko_sandbox::ToolInvocation,
            _: CancellationToken,
        ) -> std::pin::Pin<
            Box<
                dyn std::future::Future<
                        Output = Result<noko_procrun::RunResult, noko_sandbox::OciRunError>,
                    > + Send
                    + '_,
            >,
        > {
            Box::pin(async move {
                assert_eq!(invocation.read_only_files.len(), 1);
                assert_eq!(
                    invocation.read_only_files[0].1,
                    std::path::Path::new("/input/media")
                );
                if let Ok(metadata) = std::fs::metadata(&invocation.read_only_files[0].0.0) {
                    use std::os::unix::fs::PermissionsExt;
                    assert_eq!(metadata.permissions().mode() & 0o777, 0o711);
                }
                let call = self.calls.fetch_add(1, Ordering::SeqCst);
                let expected = match call % 8 {
                    0 => ("/usr/bin/ffmpeg", vec!["-version"]),
                    1 => ("/usr/bin/ffprobe", vec!["-version"]),
                    2 => ("/usr/bin/ffmpeg", vec!["-hide_banner", "-filters"]),
                    3 => ("/usr/bin/ffmpeg", vec!["-hide_banner", "-encoders"]),
                    4 => ("/usr/bin/ffmpeg", vec!["-hide_banner", "-demuxers"]),
                    5 => ("/usr/bin/ffmpeg", vec!["-hide_banner", "-protocols"]),
                    6 => (
                        "/usr/bin/ffprobe",
                        vec![
                            "-v",
                            "error",
                            "-protocol_whitelist",
                            "file,pipe",
                            "-show_streams",
                            "-show_format",
                            "-of",
                            "json",
                            "file:/input/media/input",
                        ],
                    ),
                    _ => (
                        "/usr/bin/ffmpeg",
                        vec![
                            "-nostdin",
                            "-hide_banner",
                            "-nostats",
                            "-protocol_whitelist",
                            "file,pipe",
                            "-i",
                            "file:/input/media/input",
                            "-ac",
                            "1",
                            "-ar",
                            "16000",
                            "-vn",
                            "-codec:a",
                            "libmp3lame",
                            "-b:a",
                            "48k",
                            "-f",
                            "mp3",
                            "pipe:1",
                        ],
                    ),
                };
                assert_eq!(invocation.program, std::path::Path::new(expected.0));
                assert_eq!(invocation.args, expected.1);
                let stdout: &[u8] = match call % 8 {
                    0 => b"ffmpeg version 7\n",
                    1 => b"ffprobe version 7\n",
                    2 => b"... silencedetect x\n... scale x\n... fps x\n... format x\n... aresample x\n",
                    3 => b"A..... libmp3lame x\nV..... mjpeg x\nV..... rawvideo x\n",
                    4 => b" D wav x\n D mp3 x\n D flac x\n D ogg x\n D mov,mp4 x\n D matroska,webm x\n D aac x\n",
                    5 => b"Input:\n file\n pipe\nOutput:\n file\n",
                    6 if self.audio && self.duration => br#"{"streams":[{"codec_type":"audio"}],"format":{"duration":"0.25"}}"#,
                    6 if self.audio => br#"{"streams":[{"codec_type":"audio"}],"format":{"duration":"0.5"}}"#,
                    6 => br#"{"streams":[],"format":{"duration":"0.25"}}"#,
                    _ => b"ID3synthetic",
                };
                let mut result = noko_procrun::RunResult {
                    stdout: stdout.to_vec(),
                    ..Default::default()
                };
                if let Some((index, kind)) = self.failure
                    && call == index
                {
                    match kind {
                        0 => result.exit_code = 1,
                        1 => result.signaled = true,
                        2 => result.truncated = true,
                        3 => result.survivors = 1,
                        4 => result.stdout = b"bad magic".to_vec(),
                        _ => unreachable!(),
                    }
                }
                Ok(result)
            })
        }
    }
    async fn check(fake: &Arc<Fake>) -> Result<(), noko_session::AdapterError> {
        admit(
            &(fake.clone() as Arc<dyn super::super::container::MediaContainerRunner>),
            std::path::Path::new("/usr/bin/ffmpeg"),
            std::path::Path::new("/usr/bin/ffprobe"),
            (
                "/host/audio.wav".into(),
                noko_fsafe::Identity { dev: 1, ino: 2 },
            ),
            Arc::new(()),
            std::time::SystemTime::now() + std::time::Duration::from_secs(10),
            &CancellationToken::new(),
        )
        .await
        .map(|_| ())
    }
    #[test]
    fn probe_failure_reports_exit_and_redacts_untrusted_stderr() {
        let result = noko_procrun::RunResult {
            exit_code: 42,
            stderr: b"permission denied /private/path token=secret".to_vec(),
            ..Default::default()
        };
        let error = probe_failure(&result).0;
        assert!(error.contains("exit code 42"));
        assert!(error.contains("permission denied"));
        assert!(!error.contains("/private/path"));
        assert!(!error.contains("secret"));
        assert!(error.contains("[redacted]"));
    }
    #[tokio::test]
    async fn container_admission_runs_probe_suite_through_fake_engine() {
        let fake = Arc::new(Fake {
            calls: AtomicUsize::new(0),
            digest: 'e',
            inspections: AtomicUsize::new(0),
            audio: true,
            duration: true,
            failure: None,
        });
        assert!(check(&fake).await.is_ok());
        assert_eq!(fake.calls.load(Ordering::SeqCst), 8);
    }
    #[tokio::test]
    async fn synthetic_capability_admission_requires_audio_and_duration() {
        let fake = Arc::new(Fake {
            calls: AtomicUsize::new(0),
            digest: 'e',
            inspections: AtomicUsize::new(0),
            audio: false,
            duration: true,
            failure: None,
        });
        assert!(check(&fake).await.is_err());
        assert_eq!(fake.calls.load(Ordering::SeqCst), 7);
        let bad_duration = Arc::new(Fake {
            calls: AtomicUsize::new(0),
            digest: 'e',
            inspections: AtomicUsize::new(0),
            audio: true,
            duration: false,
            failure: None,
        });
        assert!(check(&bad_duration).await.is_err());
        assert_eq!(bad_duration.calls.load(Ordering::SeqCst), 7);
    }
    #[tokio::test]
    async fn fake_runner_rejects_failed_and_corrupt_results() {
        for kind in 0..=4 {
            let index = if kind == 4 { 7 } else { 2 };
            let fake = Arc::new(Fake {
                calls: AtomicUsize::new(0),
                digest: 'e',
                inspections: AtomicUsize::new(0),
                audio: true,
                duration: true,
                failure: Some((index, kind)),
            });
            assert!(check(&fake).await.is_err());
            assert_eq!(fake.calls.load(Ordering::SeqCst), index + 1);
        }
    }
    fn grant(digit: char, root: &std::path::Path) -> super::super::MediaToolGrant {
        let image = format!("sha256:{}", digit.to_string().repeat(64));
        let runner_path = root.join("fake-runtime");
        let mut inventory = noko_sandbox::ContainerInventory::default();
        inventory
            .register(
                noko_sandbox::ContainerRuntime::Docker,
                runner_path.clone(),
                [image.clone()],
            )
            .unwrap();
        let resolved = noko_sandbox::ContainerRegistry::default()
            .resolve(
                &noko_sandbox::ContainerSelection::Concrete(
                    noko_sandbox::ContainerTarget::Runtime {
                        runtime: noko_sandbox::ContainerRuntime::Docker,
                        image: Some(image),
                        runner_path: Some(runner_path),
                    },
                ),
                &noko_sandbox::DefaultContainerOverrides::default(),
                &inventory,
            )
            .unwrap();
        super::super::MediaToolGrant {
            profile: noko_sandbox::ToolContainerProfile::new(
                resolved,
                noko_sandbox::ContainerLimits::default(),
            )
            .unwrap(),
            host: noko_sandbox::HostPaths {
                app_root: root.into(),
                owner_home: root.into(),
                state_dir: root.into(),
            },
            ffmpeg: "/usr/bin/ffmpeg".into(),
            ffprobe: "/usr/bin/ffprobe".into(),
        }
    }
    async fn profile_admit(
        profile: &super::super::tools::ToolProfile,
        fake: &Arc<Fake>,
        root: &std::path::Path,
    ) -> Result<std::sync::Arc<super::super::tools::AdmittedTools>, noko_session::AdapterError>
    {
        profile
            .admit(super::super::tools::AdmissionContext {
                parent: Arc::new(noko_fsafe::Root::open(root, true, None).unwrap()),
                parent_path: root,
                runner: &(fake.clone() as Arc<dyn super::super::container::MediaContainerRunner>),
                timeout: std::time::Duration::from_secs(10),
                cancel: &CancellationToken::new(),
            })
            .await
    }
    #[tokio::test]
    async fn admission_cache_rechecks_image_and_separates_profiles() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let a = super::super::tools::ToolProfile::new(&grant('e', &root)).unwrap();
        let b = super::super::tools::ToolProfile::new(&grant('f', &root)).unwrap();
        assert_ne!(a.identity(), b.identity());
        let fake = Arc::new(Fake {
            calls: AtomicUsize::new(0),
            digest: 'e',
            inspections: AtomicUsize::new(0),
            audio: true,
            duration: true,
            failure: None,
        });
        profile_admit(&a, &fake, &root).await.unwrap();
        let same_config = super::super::tools::ToolProfile::new(&grant('e', &root)).unwrap();
        profile_admit(&same_config, &fake, &root).await.unwrap();
        assert_eq!(fake.calls.load(Ordering::SeqCst), 8);
        assert_eq!(fake.inspections.load(Ordering::SeqCst), 2);
        let other = Arc::new(Fake {
            calls: AtomicUsize::new(0),
            digest: 'f',
            inspections: AtomicUsize::new(0),
            audio: true,
            duration: true,
            failure: None,
        });
        profile_admit(&b, &other, &root).await.unwrap();
        assert_eq!(other.calls.load(Ordering::SeqCst), 8);
    }
    struct BlockingFake {
        inner: Fake,
        started: tokio::sync::Notify,
        release: tokio::sync::Semaphore,
        inspected: tokio::sync::Notify,
    }
    impl super::super::container::MediaContainerRunner for BlockingFake {
        fn inspect(
            &self,
            cancel: CancellationToken,
            deadline: std::time::SystemTime,
        ) -> std::pin::Pin<
            Box<
                dyn std::future::Future<Output = Result<String, noko_sandbox::OciRunError>>
                    + Send
                    + '_,
            >,
        > {
            Box::pin(async move {
                let result = self.inner.inspect(cancel, deadline).await;
                self.inspected.notify_one();
                result
            })
        }
        fn run(
            &self,
            invocation: noko_sandbox::ToolInvocation,
            cancel: CancellationToken,
        ) -> std::pin::Pin<
            Box<
                dyn std::future::Future<
                        Output = Result<noko_procrun::RunResult, noko_sandbox::OciRunError>,
                    > + Send
                    + '_,
            >,
        > {
            Box::pin(async move {
                if self.inner.calls.load(Ordering::SeqCst) == 0 {
                    self.started.notify_one();
                    self.release.acquire().await.unwrap().forget();
                }
                self.inner.run(invocation, cancel).await
            })
        }
    }
    #[tokio::test]
    async fn admission_cache_serializes_same_key_without_blocking_other_keys() {
        use super::super::container::MediaContainerRunner;
        use super::super::tools::{AdmissionContext, ToolProfile};
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let a = ToolProfile::new(&grant('a', &root)).unwrap();
        let b = ToolProfile::new(&grant('b', &root)).unwrap();
        let fake = |digest| Fake {
            calls: AtomicUsize::new(0),
            digest,
            inspections: AtomicUsize::new(0),
            audio: true,
            duration: true,
            failure: None,
        };
        let slow = Arc::new(BlockingFake {
            inner: fake('a'),
            started: tokio::sync::Notify::new(),
            release: tokio::sync::Semaphore::new(0),
            inspected: tokio::sync::Notify::new(),
        });
        let fast = Arc::new(fake('b'));
        let runner_a: Arc<dyn MediaContainerRunner> = slow.clone();
        let runner_b: Arc<dyn MediaContainerRunner> = fast.clone();
        let parent = Arc::new(noko_fsafe::Root::open(&root, true, None).unwrap());
        let cancel = CancellationToken::new();
        async fn admit<'a>(
            profile: &'a ToolProfile,
            runner: &'a Arc<dyn MediaContainerRunner>,
            parent: &Arc<noko_fsafe::Root>,
            root: &'a std::path::Path,
            cancel: &'a CancellationToken,
        ) -> Result<Arc<super::super::tools::AdmittedTools>, noko_session::AdapterError> {
            profile
                .admit(AdmissionContext {
                    parent: parent.clone(),
                    parent_path: root,
                    runner,
                    timeout: std::time::Duration::from_secs(10),
                    cancel,
                })
                .await
        }
        let first = admit(&a, &runner_a, &parent, &root, &cancel);
        let second = async {
            slow.started.notified().await;
            admit(&a, &runner_a, &parent, &root, &cancel).await
        };
        let controller = async {
            while slow.inner.inspections.load(Ordering::SeqCst) < 2 {
                slow.inspected.notified().await;
            }
            tokio::time::timeout(
                std::time::Duration::from_secs(2),
                admit(&b, &runner_b, &parent, &root, &cancel),
            )
            .await
            .expect("other key blocked")
            .unwrap();
            assert_eq!(slow.inner.calls.load(Ordering::SeqCst), 0);
            slow.release.add_permits(1);
        };
        let (first, second, ()) = tokio::join!(first, second, controller);
        assert!(Arc::ptr_eq(&first.unwrap(), &second.unwrap()));
        assert_eq!(slow.inner.calls.load(Ordering::SeqCst), 8);
        assert_eq!(fast.calls.load(Ordering::SeqCst), 8);
    }
    #[tokio::test]
    async fn persistent_media_admission_reopens_and_reprobes_changed_digest() {
        use super::super::tools::forget_admissions_for_test;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let profile = super::super::tools::ToolProfile::new(&grant('a', &root)).unwrap();
        let fake = |digest| {
            Arc::new(Fake {
                calls: AtomicUsize::new(0),
                digest,
                inspections: AtomicUsize::new(0),
                audio: true,
                duration: true,
                failure: None,
            })
        };
        let first = fake('a');
        profile_admit(&profile, &first, &root).await.unwrap();
        assert_eq!(first.calls.load(Ordering::SeqCst), 8);
        forget_admissions_for_test(&root).await;
        let reopened = fake('a');
        profile_admit(&profile, &reopened, &root).await.unwrap();
        assert_eq!(reopened.inspections.load(Ordering::SeqCst), 1);
        assert_eq!(reopened.calls.load(Ordering::SeqCst), 0);
        let changed = fake('b');
        profile_admit(&profile, &changed, &root).await.unwrap();
        assert_eq!(changed.calls.load(Ordering::SeqCst), 8);
        let original = fake('a');
        profile_admit(&profile, &original, &root).await.unwrap();
        assert_eq!(original.calls.load(Ordering::SeqCst), 0);
    }
    #[tokio::test]
    async fn admission_probes_when_persistent_cache_is_unavailable() {
        use std::os::unix::fs::PermissionsExt;

        for insecure_directory in [true, false] {
            let dir = tempfile::tempdir().unwrap();
            let root = dir.path().canonicalize().unwrap();
            let media = root.join("media");
            std::fs::create_dir(&media).unwrap();
            std::fs::set_permissions(
                &media,
                std::fs::Permissions::from_mode(if insecure_directory { 0o755 } else { 0o700 }),
            )
            .unwrap();
            if !insecure_directory {
                // A directory at the cache-file path makes the atomic replacement fail.
                std::fs::create_dir(media.join("probe-cache.json")).unwrap();
            }
            let profile = super::super::tools::ToolProfile::new(&grant('a', &root)).unwrap();
            let runner = Arc::new(Fake {
                calls: AtomicUsize::new(0),
                digest: 'a',
                inspections: AtomicUsize::new(0),
                audio: true,
                duration: true,
                failure: None,
            });
            profile_admit(&profile, &runner, &root).await.unwrap();
            assert_eq!(runner.calls.load(Ordering::SeqCst), 8);
            profile_admit(&profile, &runner, &root).await.unwrap();
            assert_eq!(runner.calls.load(Ordering::SeqCst), 8);
        }
    }
    #[tokio::test]
    async fn failed_runner_results_are_not_cached() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        for kind in 0..=4 {
            let digest = char::from(b'0' + kind);
            let profile = super::super::tools::ToolProfile::new(&grant(digest, &root)).unwrap();
            let index = if kind == 4 { 7 } else { 2 };
            let bad = Arc::new(Fake {
                calls: AtomicUsize::new(0),
                digest,
                inspections: AtomicUsize::new(0),
                audio: true,
                duration: true,
                failure: Some((index, kind)),
            });
            assert!(profile_admit(&profile, &bad, &root).await.is_err());
            assert_eq!(bad.calls.load(Ordering::SeqCst), index + 1);
            let good = Arc::new(Fake {
                calls: AtomicUsize::new(0),
                digest,
                inspections: AtomicUsize::new(0),
                audio: true,
                duration: true,
                failure: None,
            });
            assert!(profile_admit(&profile, &good, &root).await.is_ok());
            assert_eq!(good.calls.load(Ordering::SeqCst), 8);
        }
    }
    #[tokio::test]
    async fn failed_probe_is_not_cached() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let profile = super::super::tools::ToolProfile::new(&grant('e', &root)).unwrap();
        let bad = Arc::new(Fake {
            calls: AtomicUsize::new(0),
            digest: 'e',
            inspections: AtomicUsize::new(0),
            audio: false,
            duration: true,
            failure: None,
        });
        assert!(profile_admit(&profile, &bad, &root).await.is_err());
        let good = Arc::new(Fake {
            calls: AtomicUsize::new(0),
            digest: 'e',
            inspections: AtomicUsize::new(0),
            audio: true,
            duration: true,
            failure: None,
        });
        assert!(profile_admit(&profile, &good, &root).await.is_ok());
        assert_eq!(good.calls.load(Ordering::SeqCst), 8);
    }
}
