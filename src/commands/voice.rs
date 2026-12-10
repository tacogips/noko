//! Voice command parsing and platform availability.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};
use noko_app_core::voice::VadConfig;
#[cfg(target_os = "macos")]
use noko_app_core::voice::{CaptureSource, Inbox, Retention, Vad};
#[cfg(target_os = "macos")]
mod helper;
use noko_cliargs::{Scanner, Token};
use std::{future::Future, path::PathBuf, pin::Pin, time::Duration};
use tokio_util::sync::CancellationToken;

struct Voice {
    help: bool,
    operation: String,
    config: VadConfig,
    inbox: Option<PathBuf>,
    device: Option<String>,
    voice_processing: Option<bool>,
    retain: Duration,
}

pub(crate) fn parse(_top: TopLevel, argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let operation = match scanner.next_token() {
        Some(Token::Positional(value)) if value == "listen" || value == "devices" => value,
        _ => return Err(UsageError(help(TopLevel::Voice).into())),
    };
    let mut voice = Voice {
        help: false,
        operation,
        config: VadConfig {
            hangover: Duration::from_millis(700),
            min_speech: Duration::from_millis(300),
            max_segment: Duration::from_millis(15000),
            pre_roll: Duration::from_millis(400),
            ..VadConfig::default()
        },
        inbox: None,
        device: None,
        voice_processing: Some(true),
        retain: Duration::from_secs(600),
    };
    while let Some(token) = scanner.next_token() {
        let (name, value) = match token {
            Token::LongFlag(name) if name == "help" => {
                voice.help = true;
                continue;
            }
            Token::ShortFlag(name) if name == "h" => {
                voice.help = true;
                continue;
            }
            Token::LongFlag(name) if voice.operation == "listen" => {
                let value = scanner
                    .consume_value(name != "threshold-db")
                    .map_err(|_| UsageError(format!("missing value for --{name}")))?;
                (name, value)
            }
            Token::AttachedValue { flag, value } if voice.operation == "listen" => (flag, value),
            _ => return Err(UsageError(help(TopLevel::Voice).into())),
        };
        if value.is_empty() {
            return Err(UsageError(format!("missing value for --{name}")));
        }
        match name.as_str() {
            "inbox" => voice.inbox = Some(PathBuf::from(value)),
            "device" => voice.device = Some(value),
            "voice-processing" => {
                voice.voice_processing = Some(value.parse().map_err(|_| {
                    UsageError("invalid --voice-processing: expected true or false".into())
                })?)
            }
            "threshold-db" => {
                let threshold = value
                    .parse::<f64>()
                    .map_err(|_| UsageError(format!("invalid --{name}")))?;
                if !threshold.is_finite() || !(-120.0..=0.0).contains(&threshold) {
                    return Err(UsageError(format!("invalid --{name}: expected -120 to 0")));
                }
                voice.config.threshold_dbfs = threshold;
            }
            "min-speech-ms" | "silence-ms" | "max-utterance-ms" | "pre-roll-ms"
            | "retain-seconds" => {
                let amount = value
                    .parse::<u64>()
                    .map_err(|_| UsageError(format!("invalid --{name}")))?;
                if name == "max-utterance-ms" && amount == 0 {
                    return Err(UsageError("--max-utterance-ms must be positive".into()));
                }
                match name.as_str() {
                    "min-speech-ms" => voice.config.min_speech = Duration::from_millis(amount),
                    "silence-ms" => voice.config.hangover = Duration::from_millis(amount),
                    "max-utterance-ms" => voice.config.max_segment = Duration::from_millis(amount),
                    "pre-roll-ms" => voice.config.pre_roll = Duration::from_millis(amount),
                    _ => voice.retain = retention_duration(amount),
                }
            }
            _ => return Err(UsageError(format!("unknown option --{name}"))),
        }
    }
    if voice.operation == "listen" && !voice.help && voice.inbox.is_none() {
        return Err(UsageError("missing required --inbox".into()));
    }
    Ok(Box::new(voice))
}
pub(crate) fn help(top: TopLevel) -> &'static str {
    match top {
        TopLevel::Voice => {
            "Usage: noko voice <listen|devices>\n\n  listen  Capture speech to an inbox\n  devices  List input devices\n\nListen options: --inbox <dir> --device <uid> --threshold-db --min-speech-ms --silence-ms --max-utterance-ms --pre-roll-ms --retain-seconds --voice-processing <true|false> (default: true)"
        }
        _ => unreachable!("incorrect command module"),
    }
}

#[cfg(not(target_os = "macos"))]
fn unavailable_reason() -> &'static str {
    if cfg!(target_os = "linux") {
        "microphone capture is not available on Linux"
    } else {
        "microphone capture is not available on this platform"
    }
}

impl Invocation for Voice {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            if self.help {
                println!("{}", help(TopLevel::Voice));
                return ExitStatus::Success;
            }
            #[cfg(target_os = "macos")]
            {
                let discovered = match ctx.voice_helper_override() {
                    Some(path) => helper::verify(&path).map(|()| path),
                    None => helper::discover(&ctx.executable),
                };
                let path = match discovered {
                    Ok(path) => path,
                    Err(error) => {
                        eprintln!("voice {} is unavailable: {error}", self.operation);
                        return ExitStatus::Failure;
                    }
                };
                if self.operation == "devices" {
                    return match helper::devices(&path, cancel).await {
                        Ok(devices) => {
                            println!("{devices}");
                            ExitStatus::Success
                        }
                        Err(error) => {
                            eprintln!("voice devices failed: {error}");
                            ExitStatus::Failure
                        }
                    };
                }
                let result = tokio::task::spawn_blocking(move || {
                    let mut source = helper::HelperCapture::start(
                        &path,
                        self.device.as_deref(),
                        self.voice_processing,
                        cancel.clone(),
                    )?;
                    let mut vad = Vad::new(self.config);
                    let inbox_path = self.inbox.expect("inbox validated by parser");
                    let inbox = Inbox::new(
                        &inbox_path,
                        Retention {
                            max_count: if self.retain == Duration::MAX {
                                usize::MAX
                            } else {
                                1000
                            },
                            max_age: self.retain,
                        },
                    );
                    let mut sequence = 0_u64;
                    let result = (|| -> std::io::Result<()> {
                        use std::io::Write;
                        let stdout = std::io::stdout();
                        let mut out = stdout.lock();
                        let mut publish = |segments: Vec<Vec<i16>>| -> std::io::Result<()> {
                            for segment in segments {
                                sequence += 1;
                                let now = std::time::SystemTime::now();
                                let timestamp = now
                                    .duration_since(std::time::UNIX_EPOCH)
                                    .unwrap_or_default()
                                    .as_nanos();
                                let name = format!("voice-{timestamp}-{sequence}.wav");
                                inbox
                                    .write(&name, &segment, now)
                                    .map_err(|error| std::io::Error::other(error.to_string()))?;
                                let path = std::fs::canonicalize(inbox_path.join(name))?;
                                let peak = segment
                                    .iter()
                                    .map(|sample| i32::from(*sample).unsigned_abs())
                                    .max()
                                    .unwrap_or(0);
                                let peak_db = if peak == 0 {
                                    -120.0
                                } else {
                                    20.0 * (f64::from(peak) / 32768.0).log10()
                                };
                                serde_json::to_writer(
                                    &mut out,
                                    &serde_json::json!({
                                        "path": path,
                                        "durationMs": segment.len() / 16,
                                        "peakDb": peak_db,
                                    }),
                                )?;
                                writeln!(out)?;
                                out.flush()?;
                            }
                            Ok(())
                        };
                        let mut buffer = [0_i16; 1600];
                        while !cancel.is_cancelled() {
                            let count = source.read(&mut buffer)?;
                            if count > buffer.len() {
                                return Err(std::io::Error::new(
                                    std::io::ErrorKind::InvalidData,
                                    "invalid capture sample count",
                                ));
                            }
                            if count == 0 {
                                break;
                            }
                            publish(vad.push(&buffer[..count]))?;
                        }
                        publish(vad.flush())
                    })();
                    let shutdown = source.shutdown();
                    result.map_err(|error| std::io::Error::other(error.to_string()))?;
                    shutdown
                })
                .await;
                match result {
                    Ok(Ok(())) => ExitStatus::Success,
                    Ok(Err(error)) => {
                        eprintln!("voice listen failed: {error}");
                        ExitStatus::Failure
                    }
                    Err(error) => {
                        eprintln!("voice listen failed: {error}");
                        ExitStatus::Failure
                    }
                }
            }
            #[cfg(not(target_os = "macos"))]
            {
                let _ = (ctx, cancel);
                eprintln!(
                    "voice {} is unavailable: {}",
                    self.operation,
                    unavailable_reason()
                );
                ExitStatus::Failure
            }
        })
    }
}

fn retention_duration(seconds: u64) -> Duration {
    if seconds == 0 {
        Duration::MAX
    } else {
        Duration::from_secs(seconds)
    }
}

#[cfg(test)]
mod tests {
    use super::retention_duration;
    use std::time::{Duration, SystemTime};

    #[test]
    fn retain_zero_keeps_existing_wav() {
        use noko_app_core::voice::{Inbox, Retention};
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().canonicalize().unwrap().join("inbox");
        let inbox = Inbox::new(
            &path,
            Retention {
                max_count: usize::MAX,
                max_age: retention_duration(0),
            },
        );
        let now = SystemTime::now();
        inbox.write("voice-first.wav", &[1], now).unwrap();
        inbox
            .write("voice-second.wav", &[2], now + Duration::from_secs(1))
            .unwrap();
        assert!(path.join("voice-first.wav").exists());
        assert!(path.join("voice-second.wav").exists());
        assert_eq!(retention_duration(600), Duration::from_secs(600));
    }
}
