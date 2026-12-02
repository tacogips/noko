//! Voice command parsing and platform availability.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};
use noko_app_core::voice::{CaptureSource, Inbox, Retention, Vad, VadConfig};
use noko_cliargs::{Scanner, Token};
use std::{
    future::Future,
    io,
    path::PathBuf,
    pin::Pin,
    time::{Duration, SystemTime},
};
use tokio_util::sync::CancellationToken;

struct Voice {
    help: bool,
    operation: String,
    config: VadConfig,
    inbox: PathBuf,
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
        config: VadConfig::default(),
        inbox: PathBuf::from(".noko/voice-inbox"),
        retain: Duration::from_secs(86400),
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
            "inbox" => voice.inbox = PathBuf::from(value),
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
                    _ => voice.retain = Duration::from_secs(amount),
                }
            }
            "device" | "voice-processing" => {
                return Err(UsageError(format!(
                    "--{name} is unsupported without a microphone capture helper"
                )));
            }
            _ => return Err(UsageError(format!("unknown option --{name}"))),
        }
    }
    Ok(Box::new(voice))
}
pub(crate) fn help(top: TopLevel) -> &'static str {
    match top {
        TopLevel::Voice => {
            "Usage: noko voice <listen|devices>\n\n  listen  Capture speech to an inbox\n  devices  List input devices\n\nListen options: --inbox --threshold-db --min-speech-ms --silence-ms --max-utterance-ms --pre-roll-ms --retain-seconds\nDevice selection and voice processing require a microphone capture helper."
        }
        _ => unreachable!("incorrect command module"),
    }
}

fn unavailable_reason() -> &'static str {
    if cfg!(target_os = "macos") {
        "the signed AVFoundation microphone capture helper is not available"
    } else if cfg!(target_os = "linux") {
        "microphone capture is not available on Linux"
    } else {
        "microphone capture is not available on this platform"
    }
}

struct UnavailableCapture;
impl CaptureSource for UnavailableCapture {
    fn devices(&self) -> io::Result<Vec<String>> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            unavailable_reason(),
        ))
    }
    fn read(&mut self, _samples: &mut [i16]) -> io::Result<usize> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            unavailable_reason(),
        ))
    }
}

impl Invocation for Voice {
    fn execute<'a>(
        self: Box<Self>,
        _ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            if self.help {
                println!("{}", help(TopLevel::Voice));
                return ExitStatus::Success;
            }
            let mut source = UnavailableCapture;
            if self.operation == "listen" {
                let mut vad = Vad::new(self.config);
                let inbox = Inbox::new(
                    self.inbox,
                    Retention {
                        max_count: 1000,
                        max_age: self.retain,
                    },
                );
                let mut sequence = 0_u64;
                let _ = noko_app_core::voice::listen(
                    &mut source,
                    &mut vad,
                    &inbox,
                    || cancel.is_cancelled(),
                    || {
                        sequence += 1;
                        (format!("voice-{sequence}.wav"), SystemTime::now())
                    },
                );
            } else {
                let _ = source.devices();
            }
            eprintln!(
                "voice {} is unavailable: {}",
                self.operation,
                unavailable_reason()
            );
            ExitStatus::Failure
        })
    }
}
