#![forbid(unsafe_code)]
//! Tier-aware command entry point for the X executables.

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
    let mut index = 0;
    while let Some(arg) = args.get(index) {
        match arg.as_str() {
            "--json" | "--pretty" => index += 1,
            "--trace-id" | "--timeout-ms" | "--retry" | "--retry-backoff" | "--retry-base-ms"
            | "--retry-max-ms" | "--media-root-dir" => {
                if args.get(index + 1).is_none() {
                    return error(2, "VALIDATION_ERROR");
                }
                index += 2;
            }
            _ => break,
        }
    }
    match args.get(index).map(String::as_str) {
        Some("version" | "--version") if args.len() == index + 1 => Outcome {
            code: 0,
            output: json!({"name": tier.binary(), "runtime": "rust", "version": env!("CARGO_PKG_VERSION")}),
        },
        Some("health") if args.len() == index + 1 => Outcome {
            code: 0,
            output: json!({"name": tier.binary(), "runtime": "rust", "status": "ok"}),
        },
        Some(_) => error(10, "UNSUPPORTED"),
        None => error(2, "VALIDATION_ERROR"),
    }
}

fn error(code: i32, name: &str) -> Outcome {
    Outcome {
        code,
        output: json!({"ok": false, "error": {"code": name}}),
    }
}

#[cfg(test)]
mod tests {
    use super::{Tier, run};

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
}
