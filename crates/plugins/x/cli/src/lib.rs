#![forbid(unsafe_code)]
//! Tier-aware command entry point for the X executables.

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks;

use std::{collections::BTreeSet, time::Duration};

use noko_plugin_x_core::error::XErrorCode;
use serde_json::{Value, json};

/// The capability tier selected by the executable.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Tier {
    /// Read-only operations.
    Reader,
    /// Write-only operations.
    Writer,
}

impl Tier {
    fn binary(self) -> &'static str {
        match self {
            Self::Reader => "noko-x-reader",
            Self::Writer => "noko-x-writer",
        }
    }
}

/// A command result and process exit code.
#[derive(Debug, PartialEq)]
pub struct Outcome {
    /// Shell exit status.
    pub code: i32,
    /// JSON output value.
    pub output: Value,
}

/// Evaluate the commands currently available without provider access.
/// Unimplemented commands fail closed rather than reporting false success.
#[must_use]
pub fn run(tier: Tier, args: &[String]) -> Outcome {
    let Ok(index) = command_start(args) else {
        return error(XErrorCode::ValidationError);
    };
    match args.get(index).map(String::as_str) {
        Some("version" | "--version" | "-V") if args.len() == index + 1 => Outcome {
            code: 0,
            output: json!({"name": tier.binary(), "runtime": "rust", "version": env!("CARGO_PKG_VERSION")}),
        },
        Some("health") if args.len() == index + 1 => Outcome {
            code: 0,
            output: json!({"name": tier.binary(), "runtime": "rust", "status": "ok"}),
        },
        Some("capabilities")
            if args.get(index + 1).map(String::as_str) == Some("list")
                && args.len() == index + 2 =>
        {
            Outcome {
                code: 0,
                output: json!({"commands": match tier {
                    Tier::Reader => vec!["version", "health", "graphql query", "sdk-query", "collect", "digest", "stream sample", "stream filtered", "capabilities list"],
                    Tier::Writer => vec!["version", "health", "graphql query", "capabilities list"],
                }}),
            }
        }
        Some(_) => error(XErrorCode::Unsupported),
        None => error(XErrorCode::ValidationError),
    }
}

/// Arguments for the reader's canonical GraphQL query command.
#[derive(Debug, PartialEq, Eq)]
pub struct ReaderGraphqlQuery<'a> {
    /// One GraphQL document.
    pub document: &'a str,
    /// Deadline for the provider request and response.
    pub timeout: Duration,
    /// Wrap the GraphQL result in the CLI JSON envelope.
    pub json: bool,
    /// Pretty-print the CLI output.
    pub pretty: bool,
}

/// Workflow read options for a command that takes its input on standard input.
#[derive(Debug, PartialEq, Eq)]
pub struct ReaderSdkQuery {
    /// Workflow timeout for the read.
    pub timeout: Duration,
    /// Wrap the result in the CLI JSON envelope.
    pub json: bool,
    /// Pretty-print the CLI output.
    pub pretty: bool,
}

/// Available streaming endpoints.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum StreamKind {
    /// Sampled public posts.
    Sample,
    /// Posts matching the configured filtering rules.
    Filtered,
}

/// Reader stream command or its help page.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ReaderStream {
    /// Display stream usage.
    Help,
    /// Start a bounded stream.
    Run {
        /// Stream endpoint.
        kind: StreamKind,
        /// Maximum number of events to emit.
        max_events: usize,
        /// Maximum stream lifetime.
        duration: Duration,
    },
}

/// List the reader's supported streaming commands and options.
pub const STREAM_HELP: &str = "Usage: noko-x-reader stream <sample|filtered> [--max-events 1..1000] [--duration 1s..86400s]\n\nCommands:\n  sample    Stream sampled posts\n  filtered  Stream posts matching filtering rules\n\nOptions:\n  --max-events <COUNT>  Maximum events (default: 100)\n  --duration <SECONDS>  Maximum duration in seconds (default: 30s)";

/// Top-level reader command help.
pub const READER_HELP: &str = "Usage: noko-x-reader <COMMAND>\n\nCommands:\n  graphql query    Execute a GraphQL read\n  sdk-query        Execute an SDK query from standard input\n  collect          Collect results from standard input\n  digest           Process a digest from standard input\n  stream           Stream sampled or filtered posts\n  capabilities list  List available commands\n  health           Show health\n  version          Show version";

/// Recognize and validate a reader stream command before resolving credentials.
pub fn reader_stream(args: &[String]) -> Result<Option<ReaderStream>, Outcome> {
    let index = command_start(args).map_err(|()| error(XErrorCode::ValidationError))?;
    if args.get(index).map(String::as_str) != Some("stream") {
        return Ok(None);
    }
    let invalid = || error(XErrorCode::ValidationError);
    if index != 0 {
        return Err(invalid());
    }
    let kind = match args.get(index + 1).map(String::as_str) {
        Some("--help" | "-h") if args.len() == index + 2 => return Ok(Some(ReaderStream::Help)),
        Some("sample") => StreamKind::Sample,
        Some("filtered") => StreamKind::Filtered,
        _ => return Err(invalid()),
    };
    if args.len() == index + 3 && matches!(args[index + 2].as_str(), "--help" | "-h") {
        return Ok(Some(ReaderStream::Help));
    }
    let mut flags = args[index + 2..].iter();
    let mut seen = BTreeSet::new();
    let mut max_events = 100;
    let mut duration = Duration::from_secs(30);
    while let Some(flag) = flags.next() {
        if !seen.insert(flag.as_str()) {
            return Err(invalid());
        }
        let value = flags.next().ok_or_else(invalid)?;
        match flag.as_str() {
            "--max-events" => {
                max_events = value
                    .parse::<usize>()
                    .ok()
                    .filter(|n| (1..=1000).contains(n))
                    .ok_or_else(invalid)?;
            }
            "--duration" => {
                let seconds = value
                    .strip_suffix('s')
                    .unwrap_or(value)
                    .parse::<u64>()
                    .ok()
                    .filter(|n| (1..=86_400).contains(n))
                    .ok_or_else(invalid)?;
                duration = Duration::from_secs(seconds);
            }
            _ => return Err(invalid()),
        }
    }
    Ok(Some(ReaderStream::Run {
        kind,
        max_events,
        duration,
    }))
}

/// Recognize `sdk-query` and validate its workflow flags without reading standard input.
pub fn reader_sdk_query(args: &[String]) -> Result<Option<ReaderSdkQuery>, Outcome> {
    reader_stdin_command(args, "sdk-query", ReaderOptionsPolicy::Sdk)
}

/// Recognize `collect` and validate its workflow flags without reading standard input.
pub fn reader_collect(args: &[String]) -> Result<Option<ReaderSdkQuery>, Outcome> {
    reader_stdin_command(args, "collect", ReaderOptionsPolicy::Sdk)
}

/// Recognize the local `digest` command and its output flags.
pub fn reader_digest(args: &[String]) -> Result<Option<ReaderSdkQuery>, Outcome> {
    reader_stdin_command(args, "digest", ReaderOptionsPolicy::Digest)
}

fn reader_stdin_command(
    args: &[String],
    command: &str,
    policy: ReaderOptionsPolicy,
) -> Result<Option<ReaderSdkQuery>, Outcome> {
    let index = command_start(args).map_err(|()| error(XErrorCode::ValidationError))?;
    if args.get(index).map(String::as_str) != Some(command) {
        return Ok(None);
    }
    reader_options(args[..index].iter().chain(&args[index + 1..]), policy).map(Some)
}

/// Parse reader GraphQL options while leaving shared and unsupported commands to `run`.
pub fn reader_graphql_query(args: &[String]) -> Result<Option<ReaderGraphqlQuery<'_>>, Outcome> {
    let index = command_start(args).map_err(|()| error(XErrorCode::ValidationError))?;
    if args.get(index).map(String::as_str) != Some("graphql") {
        return Ok(None);
    }
    let invalid = || error(XErrorCode::ValidationError);
    match args.get(index + 1).map(String::as_str) {
        Some("query") => {}
        Some(_) => return Ok(None),
        None => return Err(invalid()),
    }
    let document = args
        .get(index + 2)
        .filter(|value| !value.starts_with("--"))
        .ok_or_else(invalid)?;
    let options = reader_options(
        args[..index].iter().chain(&args[index + 3..]),
        ReaderOptionsPolicy::Graphql,
    )?;
    Ok(Some(ReaderGraphqlQuery {
        document,
        timeout: options.timeout,
        json: options.json,
        pretty: options.pretty,
    }))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ReaderOptionsPolicy {
    Graphql,
    Sdk,
    Digest,
}

fn reader_options<'a>(
    mut flags: impl Iterator<Item = &'a String>,
    policy: ReaderOptionsPolicy,
) -> Result<ReaderSdkQuery, Outcome> {
    let invalid = || error(XErrorCode::ValidationError);
    let mut options = ReaderSdkQuery {
        timeout: Duration::from_secs(30),
        json: false,
        pretty: false,
    };
    let mut seen = BTreeSet::new();
    while let Some(flag) = flags.next() {
        if policy != ReaderOptionsPolicy::Graphql && !seen.insert(flag.as_str()) {
            return Err(invalid());
        }
        match flag.as_str() {
            "--json" => options.json = true,
            "--pretty" => options.pretty = true,
            "--timeout-ms" if policy != ReaderOptionsPolicy::Digest => {
                let timeout = flags
                    .next()
                    .and_then(|value| value.parse::<u64>().ok())
                    .filter(|value| (1..=600_000).contains(value))
                    .ok_or_else(invalid)?;
                options.timeout = Duration::from_millis(timeout);
            }
            "--retry" if policy != ReaderOptionsPolicy::Digest => {
                if flags.next().and_then(|value| value.parse::<u32>().ok()) != Some(0) {
                    return Err(invalid());
                }
            }
            "--trace-id" | "--retry-backoff" | "--retry-base-ms" | "--retry-max-ms"
            | "--media-root-dir"
                if policy == ReaderOptionsPolicy::Graphql =>
            {
                flags
                    .next()
                    .filter(|value| !value.starts_with("--"))
                    .ok_or_else(invalid)?;
            }
            _ => return Err(invalid()),
        }
    }
    Ok(options)
}

fn command_start(args: &[String]) -> Result<usize, ()> {
    let mut index = 0;
    while let Some(arg) = args.get(index) {
        match arg.as_str() {
            "--json" | "--pretty" => index += 1,
            "--trace-id" | "--timeout-ms" | "--retry" | "--retry-backoff" | "--retry-base-ms"
            | "--retry-max-ms" | "--media-root-dir" => {
                args.get(index + 1)
                    .filter(|value| !value.starts_with("--"))
                    .ok_or(())?;
                index += 2;
            }
            _ => break,
        }
    }
    Ok(index)
}

/// Describe an error using its stable, provider-independent code.
#[must_use]
pub fn error(category: XErrorCode) -> Outcome {
    Outcome {
        code: category.exit_code(),
        output: json!({"ok": false, "error": {"code": category.as_str()}}),
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn short_version_matches_long_version() {
        for tier in [super::Tier::Reader, super::Tier::Writer] {
            let short = super::run(tier, &["-V".into()]);
            let long = super::run(tier, &["--version".into()]);
            assert_eq!(short.code, long.code);
            assert_eq!(short.output, long.output);
        }
    }
    use super::{
        ReaderSdkQuery, ReaderStream, StreamKind, Tier, reader_collect, reader_digest,
        reader_graphql_query, reader_sdk_query, reader_stream, run,
    };
    use std::time::Duration;

    fn argv(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| (*value).to_owned()).collect()
    }

    #[test]
    fn graphql_rejects_flag_shaped_option_values() {
        for args in [
            &["--trace-id", "--json", "graphql", "query", "{ me { id } }"][..],
            &["graphql", "query", "{ me { id } }", "--trace-id", "--json"],
        ] {
            assert_eq!(reader_graphql_query(&argv(args)).unwrap_err().code, 2);
        }
    }

    #[test]
    fn stream_command_checks_bounds_and_defaults() {
        assert_eq!(
            reader_stream(&argv(&["stream", "sample"])).unwrap(),
            Some(ReaderStream::Run {
                kind: StreamKind::Sample,
                max_events: 100,
                duration: Duration::from_secs(30),
            })
        );
        assert_eq!(
            reader_stream(&argv(&[
                "stream",
                "filtered",
                "--max-events",
                "1000",
                "--duration",
                "86400s"
            ]))
            .unwrap(),
            Some(ReaderStream::Run {
                kind: StreamKind::Filtered,
                max_events: 1000,
                duration: Duration::from_secs(86400),
            })
        );
        assert_eq!(
            reader_stream(&argv(&["stream", "--help"])).unwrap(),
            Some(ReaderStream::Help)
        );
        for args in [
            &["stream", "sample", "--max-events", "0"][..],
            &["stream", "sample", "--max-events", "1001"],
            &["stream", "sample", "--duration", "0s"],
            &["stream", "filtered", "--duration", "86401s"],
            &["stream", "sample", "--duration", "1s", "--duration", "2s"],
            &["stream", "other"],
        ] {
            assert_eq!(reader_stream(&argv(args)).unwrap_err().code, 2, "{args:?}");
        }
    }

    #[test]
    fn writer_fails_closed_for_read_commands() {
        for command in ["graphql", "stream", "collect", "digest", "sdk-query"] {
            let result = run(Tier::Writer, &[command.into()]);
            assert_eq!(result.code, 10);
            assert_eq!(result.output["error"]["code"], "UNSUPPORTED");
        }
    }

    #[test]
    fn identity_reports_the_selected_binary() {
        for (tier, name) in [
            (Tier::Reader, "noko-x-reader"),
            (Tier::Writer, "noko-x-writer"),
        ] {
            let result = run(tier, &["version".into()]);
            assert_eq!(result.code, 0);
            assert_eq!(result.output["name"], name);
            assert_eq!(result.output["runtime"], "rust");
        }
    }

    #[test]
    fn sdk_query_accepts_only_the_bounded_workflow_options() {
        assert_eq!(
            reader_sdk_query(&argv(&["sdk-query"])).unwrap(),
            Some(ReaderSdkQuery {
                timeout: Duration::from_secs(30),
                json: false,
                pretty: false,
            })
        );
        let options = reader_sdk_query(&argv(&[
            "--json",
            "--timeout-ms",
            "600000",
            "sdk-query",
            "--pretty",
            "--retry",
            "0",
        ]))
        .unwrap()
        .unwrap();
        assert_eq!(options.timeout, Duration::from_millis(600_000));
        assert!(options.json);
        assert!(options.pretty);
        assert_eq!(
            reader_sdk_query(&argv(&["graphql", "query", "{ accountMe { id } }"])).unwrap(),
            None
        );
    }

    #[test]
    fn sdk_query_rejects_positional_config_and_ambiguous_flags() {
        for invalid in [
            &["sdk-query", "{\"operation\":\"accountMe\"}"][..],
            &["sdk-query", "-"],
            &["sdk-query", "--timeout-ms"],
            &["sdk-query", "--timeout-ms", "0"],
            &["sdk-query", "--timeout-ms", "600001"],
            &["sdk-query", "--timeout-ms", "later"],
            &["sdk-query", "--retry"],
            &["sdk-query", "--retry", "1"],
            &["sdk-query", "--retry", "no"],
            &["--json", "sdk-query", "--json"],
            &["--pretty", "sdk-query", "--pretty"],
            &["--timeout-ms", "1", "sdk-query", "--timeout-ms", "2"],
            &["sdk-query", "--retry", "0", "--retry", "0"],
            &["--trace-id", "fixture", "sdk-query"],
            &["sdk-query", "--media-root-dir", "/fixture"],
            &["sdk-query", "--unknown"],
            &["sdk-query", "--"],
        ] {
            let outcome = reader_sdk_query(&argv(invalid)).unwrap_err();
            assert_eq!(outcome.code, 2, "{invalid:?}");
            assert_eq!(outcome.output["error"]["code"], "VALIDATION_ERROR");
        }
    }

    #[test]
    fn graphql_keeps_its_document_and_legacy_option_behavior() {
        let args = argv(&[
            "--timeout-ms",
            "5",
            "--trace-id",
            "fixture",
            "graphql",
            "query",
            "{ accountMe { id } }",
            "--timeout-ms",
            "20",
            "--retry",
            "0",
            "--pretty",
        ]);
        let options = reader_graphql_query(&args).unwrap().unwrap();
        assert_eq!(options.document, "{ accountMe { id } }");
        assert_eq!(options.timeout, Duration::from_millis(20));
        assert!(options.pretty);
        assert!(!options.json);
        assert_eq!(
            run(
                Tier::Writer,
                &argv(&["--json", "sdk-query", "--retry", "0"])
            )
            .output["error"]["code"],
            "UNSUPPORTED"
        );
    }
    #[test]
    fn collect_shares_stdin_reader_flags_without_claiming_other_commands() {
        let options = reader_collect(&argv(&[
            "--pretty",
            "collect",
            "--retry",
            "0",
            "--timeout-ms",
            "250",
        ]))
        .unwrap()
        .unwrap();
        assert!(options.pretty);
        assert_eq!(options.timeout, Duration::from_millis(250));
        assert_eq!(reader_collect(&argv(&["sdk-query"])).unwrap(), None);
        for invalid in [
            &["collect", "lookup"][..],
            &["collect", "--retry", "1"][..],
            &["--json", "collect", "--json"][..],
        ] {
            assert_eq!(reader_collect(&argv(invalid)).unwrap_err().code, 2);
        }
    }
    #[test]
    fn digest_admits_only_local_output_flags() {
        let options = reader_digest(&argv(&["--json", "digest", "--pretty"]))
            .unwrap()
            .unwrap();
        assert!(options.json);
        assert!(options.pretty);
        assert_eq!(reader_digest(&argv(&["collect"])).unwrap(), None);
        for invalid in [
            &["digest", "read-state"][..],
            &["digest", "--retry", "0"][..],
            &["--timeout-ms", "250", "digest"][..],
            &["--json", "digest", "--json"][..],
        ] {
            assert_eq!(reader_digest(&argv(invalid)).unwrap_err().code, 2);
        }
    }
}
