//! Fixed invocation construction for the future seekable media routes.
//! A caller must supply a freshly opened, identity-checked input descriptor.
use super::stage::InputMount;
use super::tools::AdmittedTool;
use noko_procrun::RunResult;
use noko_sandbox::ToolInvocation;
use noko_session::AdapterError;
use std::{
    path::PathBuf,
    sync::Arc,
    time::{Duration, SystemTime},
};
use tokio_util::sync::CancellationToken;

pub(super) const FORMATS: &str = "wav,mp3,flac,ogg,mov,matroska,aac";
const MAX_SEGMENT: u64 = 25_000_000;

pub(super) enum Operation {
    Probe,
    Silences,
    SilencesConfigured {
        noise: f64,
        min_seconds: f64,
    },
    Cut {
        start: f64,
        duration: f64,
    },
    Normalize,
    Gray {
        frames: u32,
        interval: f64,
    },
    Jpeg {
        timestamp: f64,
        width: u32,
        last_retry: bool,
    },
}

impl Operation {
    fn pool_weight(&self) -> u8 {
        match self {
            Self::Cut { .. } | Self::Normalize => 2,
            Self::Probe
            | Self::Silences
            | Self::SilencesConfigured { .. }
            | Self::Gray { .. }
            | Self::Jpeg { .. } => 1,
        }
    }
}

/// The stage must remain held if process shutdown cannot be verified.
pub(super) struct Execution<'a> {
    pub tool: &'a AdmittedTool,
    pub runner: &'a Arc<dyn super::container::MediaContainerRunner>,
    pub custody: Arc<dyn Send + Sync>,
    pub cancel: &'a CancellationToken,
    pub deadline: tokio::time::Instant,
    pub timeout: Duration,
    pub input: InputMount,
    pub operation: Operation,
}

/// Run only a capability-admitted tool with fail-stop process custody.
pub(super) enum RunError {
    Unsafe(AdapterError),
    ProcessExit,
    Cancelled,
}
impl From<AdapterError> for RunError {
    fn from(error: AdapterError) -> Self {
        Self::Unsafe(error)
    }
}
pub(super) async fn run(execution: Execution<'_>) -> Result<RunResult, AdapterError> {
    run_frame(execution).await.map_err(|error| match error {
        RunError::Unsafe(error) => error,
        RunError::ProcessExit | RunError::Cancelled => invalid(),
    })
}
pub(super) async fn run_frame(execution: Execution<'_>) -> Result<RunResult, RunError> {
    let Execution {
        tool,
        runner,
        custody,
        cancel,
        deadline,
        timeout,
        input,
        operation,
    } = execution;
    if cancel.is_cancelled() {
        return Err(invalid().into());
    }
    let timeout = timeout.min(deadline.saturating_duration_since(tokio::time::Instant::now()));
    let probe = matches!(operation, Operation::Probe);
    let mp3 = matches!(operation, Operation::Cut { .. } | Operation::Normalize);
    let jpeg = matches!(operation, Operation::Jpeg { .. });
    let gray_size = match operation {
        Operation::Gray { frames, .. } => Some(u64::from(frames) * 272),
        _ => None,
    };
    let weight = operation.pool_weight();
    let command = invocation(tool, &input, operation, timeout)?;
    let stdout_limit = command.stdout_limit;
    let stderr_limit = command.stderr_limit;
    let result = super::container::run_with_custody_weighted(
        runner.clone(),
        command,
        cancel.clone(),
        custody,
        weight,
    )
    .await
    .map_err(|error| match error {
        noko_sandbox::OciRunError::Process(noko_procrun::ProcrunError::Cancelled) => {
            RunError::Cancelled
        }
        _ => RunError::Unsafe(invalid()),
    })?;
    if cancel.is_cancelled() {
        return Err(invalid().into());
    }
    if result.signaled || result.truncated || result.survivors != 0 {
        return Err(invalid().into());
    }
    classify_exit(result.exit_code)?;
    if jpeg && result.stdout.is_empty() {
        return Err(RunError::ProcessExit);
    }
    if result.stdout.len() as u64 > stdout_limit
        || result.stderr.len() as u64 > stderr_limit
        || gray_size
            .is_some_and(|size| result.stdout.len() as u64 > size || result.stdout.len() % 272 != 0)
        || (mp3
            && !(result.stdout.starts_with(b"ID3")
                || result.stdout.first() == Some(&0xff)
                    && result.stdout.get(1).is_some_and(|b| b & 0xe0 == 0xe0)))
        || (jpeg && !result.stdout.starts_with(&[0xff, 0xd8]))
    {
        return Err(invalid().into());
    }
    if probe {
        validate_probe(&result.stdout)?;
    }
    Ok(result)
}

fn classify_exit(code: i32) -> Result<(), RunError> {
    match code {
        0 => Ok(()),
        125 => Err(invalid().into()),
        _ => Err(RunError::ProcessExit),
    }
}

fn validate_probe(bytes: &[u8]) -> Result<(), AdapterError> {
    let value: serde_json::Value = serde_json::from_slice(bytes).map_err(|_| invalid())?;
    let duration = value
        .pointer("/format/duration")
        .and_then(serde_json::Value::as_str)
        .and_then(|value| value.parse::<f64>().ok())
        .filter(|value| value.is_finite() && *value > 0.0 && *value <= 14_400.0)
        .ok_or_else(invalid)?;
    let _ = duration;
    if !value
        .get("streams")
        .and_then(serde_json::Value::as_array)
        .is_some_and(|streams| {
            streams.iter().any(|stream| {
                matches!(
                    stream.get("codec_type").and_then(serde_json::Value::as_str),
                    Some("audio" | "video")
                )
            })
        })
    {
        return Err(invalid());
    }
    Ok(())
}

fn invalid() -> AdapterError {
    AdapterError("invalid media operation".into())
}
fn number(value: f64) -> Result<String, AdapterError> {
    if !value.is_finite() || !(0.0..=14_400.0).contains(&value) {
        return Err(invalid());
    }
    Ok(format!("{value:.6}"))
}

/// Construct argv solely from host-selected operations and validated numbers.
pub(super) fn invocation(
    tool: &AdmittedTool,
    input: &InputMount,
    operation: Operation,
    timeout: Duration,
) -> Result<ToolInvocation, AdapterError> {
    let path = tool.program();
    if timeout.is_zero() || !path.is_absolute() || !input.path.is_absolute() {
        return Err(invalid());
    }
    let mut args = Vec::<String>::new();
    let probe = matches!(operation, Operation::Probe);
    if !probe {
        args.extend(["-nostdin".into(), "-hide_banner".into(), "-nostats".into()]);
    }
    args.extend([
        "-protocol_whitelist".into(),
        "file,pipe".into(),
        "-format_whitelist".into(),
        FORMATS.into(),
    ]);
    if let Operation::Cut { start, duration } = &operation {
        if *duration <= 0.0 {
            return Err(invalid());
        }
        args.extend([
            "-ss".into(),
            number(*start)?,
            "-t".into(),
            number(*duration)?,
        ]);
    }
    if let Operation::Jpeg {
        timestamp,
        last_retry,
        ..
    } = &operation
    {
        if *last_retry {
            args.extend(["-sseof".into(), "-0.1".into()]);
        } else {
            args.extend(["-ss".into(), number(*timestamp)?]);
        }
    }
    if !probe {
        args.push("-i".into());
    }
    args.push("file:/input/media/input".into());
    let (stdout, stderr) = match operation {
        Operation::Probe => {
            args.extend(
                [
                    "-v",
                    "error",
                    "-show_streams",
                    "-show_format",
                    "-of",
                    "json",
                ]
                .map(str::to_owned),
            );
            (64 * 1024, 64 * 1024)
        }
        Operation::Silences | Operation::SilencesConfigured { .. } => {
            let filter = match operation {
                Operation::SilencesConfigured { noise, min_seconds }
                    if noise.is_finite()
                        && (-100.0..=0.0).contains(&noise)
                        && min_seconds.is_finite()
                        && (0.05..=10.0).contains(&min_seconds) =>
                {
                    format!("silencedetect=noise={noise:.6}dB:d={min_seconds:.6}")
                }
                Operation::Silences => "silencedetect=noise=-35dB:d=0.5".into(),
                _ => return Err(invalid()),
            };
            args.extend([
                "-af".into(),
                filter,
                "-f".into(),
                "null".into(),
                "pipe:1".into(),
            ]);
            (0, 4 * 1024 * 1024)
        }
        Operation::Cut { duration, .. } => {
            args.extend(
                [
                    "-vn",
                    "-codec:a",
                    "libmp3lame",
                    "-b:a",
                    "48k",
                    "-f",
                    "mp3",
                    "pipe:1",
                ]
                .map(str::to_owned),
            );
            (
                ((duration * 6000.0).ceil() as u64)
                    .saturating_add(64 * 1024)
                    .min(MAX_SEGMENT),
                64 * 1024,
            )
        }
        Operation::Normalize => {
            args.extend(["-ac".into(), "1".into(), "-ar".into(), "16000".into()]);
            args.extend(
                [
                    "-vn",
                    "-codec:a",
                    "libmp3lame",
                    "-b:a",
                    "48k",
                    "-f",
                    "mp3",
                    "pipe:1",
                ]
                .map(str::to_owned),
            );
            (96 * 1024 * 1024, 64 * 1024)
        }
        Operation::Gray { frames, interval } => {
            if frames == 0 || frames > 10_000 {
                return Err(invalid());
            }
            args.extend([
                "-vf".into(),
                format!(
                    "fps=1/{}:round=up,scale=17:16:flags=area,format=gray",
                    number(interval)?
                ),
                "-frames:v".into(),
                frames.to_string(),
                "-f".into(),
                "rawvideo".into(),
                "pipe:1".into(),
            ]);
            (u64::from(frames) * 272, 64 * 1024)
        }
        Operation::Jpeg { width, .. } => {
            if !(2..=7680).contains(&width) {
                return Err(invalid());
            }
            args.extend(["-vf".into(), format!("scale={width}:-2")]);
            args.extend(
                [
                    "-frames:v",
                    "1",
                    "-f",
                    "image2pipe",
                    "-vcodec",
                    "mjpeg",
                    "pipe:1",
                ]
                .map(str::to_owned),
            );
            (10_000_000, 64 * 1024)
        }
    };
    Ok(ToolInvocation {
        program: path.to_owned(),
        args,
        read_only_files: vec![(
            (input.path.clone(), input.identity),
            PathBuf::from("/input/media"),
        )],
        stdout_limit: stdout,
        stderr_limit: stderr.max(1),
        deadline: SystemTime::now().checked_add(timeout).ok_or_else(invalid)?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn normalize_uses_weight_two() {
        assert_eq!(Operation::Normalize.pool_weight(), 2);
    }
    #[test]
    fn commands_use_fixed_protocol_and_mounted_input() {
        let command = build(Operation::Cut {
            start: 1.0,
            duration: 2.0,
        })
        .unwrap();
        assert_eq!(command.read_only_files.len(), 1);
        assert!(command.args.contains(&"file:/input/media/input".to_owned()));
        assert!(command.args.contains(&"pipe:1".to_owned()));
        assert!(!command.args.iter().any(|a| a.contains("/dev/fd")));
    }

    #[test]
    fn nonzero_exit_maps_to_process_exit_for_jpeg_retry() {
        assert!(matches!(classify_exit(1), Err(RunError::ProcessExit)));
        assert!(matches!(classify_exit(125), Err(RunError::Unsafe(_))));
        assert!(classify_exit(0).is_ok());
    }

    #[tokio::test]
    async fn container_exit_status_reaches_media_caller() {
        use std::{future::Future, pin::Pin};
        struct ExitRunner(i32);
        impl super::super::container::MediaContainerRunner for ExitRunner {
            fn run(
                &self,
                _: ToolInvocation,
                _: CancellationToken,
            ) -> Pin<
                Box<dyn Future<Output = Result<RunResult, noko_sandbox::OciRunError>> + Send + '_>,
            > {
                Box::pin(async move {
                    Ok(RunResult {
                        exit_code: self.0,
                        stdout: vec![0xff, 0xd8],
                        ..RunResult::default()
                    })
                })
            }
        }
        for (code, expected_process_exit) in [(1, true), (125, false)] {
            let tool = AdmittedTool::test_tool("/usr/bin/ffmpeg");
            let runner: Arc<dyn super::super::container::MediaContainerRunner> =
                Arc::new(ExitRunner(code));
            let cancel = CancellationToken::new();
            let result = run_frame(Execution {
                tool: &tool,
                runner: &runner,
                custody: Arc::new(()),
                cancel: &cancel,
                deadline: tokio::time::Instant::now() + Duration::from_secs(5),
                timeout: Duration::from_secs(5),
                input: InputMount {
                    path: PathBuf::from("/tmp/input"),
                    identity: noko_fsafe::Identity { dev: 1, ino: 1 },
                },
                operation: Operation::Jpeg {
                    timestamp: 0.0,
                    width: 640,
                    last_retry: false,
                },
            })
            .await;
            assert_eq!(
                matches!(result, Err(RunError::ProcessExit)),
                expected_process_exit
            );
            if !expected_process_exit {
                assert!(matches!(result, Err(RunError::Unsafe(_))));
            }
        }
    }

    #[test]
    fn video_sampling_uses_interval_and_hash_geometry() {
        let gray = build(Operation::Gray {
            frames: 4,
            interval: 2.5,
        })
        .unwrap();
        assert!(
            gray.args
                .iter()
                .any(|arg| arg == "fps=1/2.500000:round=up,scale=17:16:flags=area,format=gray")
        );
        assert_eq!(gray.stdout_limit, 4 * 272);
        let retry = build(Operation::Jpeg {
            timestamp: 7.5,
            width: 640,
            last_retry: true,
        })
        .unwrap();
        assert!(retry.args.windows(2).any(|pair| pair == ["-sseof", "-0.1"]));
        assert!(retry.args.iter().any(|arg| arg == "scale=640:-2"));
    }

    fn build(operation: Operation) -> Result<ToolInvocation, AdapterError> {
        invocation(
            &AdmittedTool::test_tool("/usr/bin/tool"),
            &InputMount {
                path: PathBuf::from("/tmp/input"),
                identity: noko_fsafe::Identity { dev: 1, ino: 1 },
            },
            operation,
            Duration::from_secs(1),
        )
    }

    #[test]
    fn operation_arguments_and_limits_are_fixed() {
        let cases = [
            (Operation::Probe, 64 * 1024, "-show_format"),
            (Operation::Silences, 0, "silencedetect=noise=-35dB:d=0.5"),
            (
                Operation::Cut {
                    start: 1.0,
                    duration: 2.0,
                },
                77_536,
                "mp3",
            ),
            (Operation::Normalize, 96 * 1024 * 1024, "mp3"),
            (
                Operation::Gray {
                    frames: 10,
                    interval: 1.0,
                },
                2720,
                "rawvideo",
            ),
            (
                Operation::Jpeg {
                    timestamp: 1.0,
                    width: 960,
                    last_retry: false,
                },
                10_000_000,
                "mjpeg",
            ),
        ];
        for (operation, limit, marker) in cases {
            let command = build(operation).unwrap();
            assert_eq!(command.stdout_limit, limit);
            assert!(command.args.iter().any(|arg| arg == marker));
            assert!(
                command
                    .args
                    .windows(2)
                    .any(|a| a == ["-protocol_whitelist", "file,pipe"])
            );
            assert!(
                command
                    .args
                    .windows(2)
                    .any(|a| a == ["-format_whitelist", FORMATS])
            );
            assert!(
                command
                    .args
                    .iter()
                    .any(|arg| arg == "file:/input/media/input")
            );
            assert!(!command.args.iter().any(|arg| arg.contains("/dev/fd")));
            if marker == "-show_format" {
                assert!(!command.args.iter().any(|arg| arg == "-nostdin"));
            } else {
                assert!(command.args.iter().any(|arg| arg == "pipe:1"));
                assert!(command.args.iter().any(|arg| arg == "-nostdin"));
            }
        }
    }

    #[test]
    fn probe_requires_bounded_duration_and_media_stream() {
        assert!(
            validate_probe(br#"{"format":{"duration":"0.25"},"streams":[{"codec_type":"audio"}]}"#)
                .is_ok()
        );
        for input in [
            br#"{"format":{},"streams":[{"codec_type":"audio"}]}"#.as_slice(),
            br#"{"format":{"duration":"NaN"},"streams":[{"codec_type":"audio"}]}"#,
            br#"{"format":{"duration":"14401"},"streams":[{"codec_type":"video"}]}"#,
            br#"{"format":{"duration":"1"},"streams":[]}"#,
        ] {
            assert!(validate_probe(input).is_err());
        }
    }

    #[test]
    fn rejects_out_of_range_parameters() {
        assert!(
            build(Operation::Gray {
                frames: 0,
                interval: 1.0
            })
            .is_err()
        );
        assert!(
            build(Operation::Gray {
                frames: 10_001,
                interval: 1.0
            })
            .is_err()
        );
        assert!(
            build(Operation::Jpeg {
                timestamp: f64::NAN,
                width: 960,
                last_retry: false
            })
            .is_err()
        );
        assert!(
            build(Operation::Cut {
                start: -1.0,
                duration: 2.0
            })
            .is_err()
        );
        assert!(
            build(Operation::Cut {
                start: 0.0,
                duration: 0.0
            })
            .is_err()
        );
    }
}
