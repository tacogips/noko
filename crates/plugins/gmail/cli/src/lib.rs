#![forbid(unsafe_code)]

use noko_plugin_gmail_core::GmailMode;

/// A local command response, before credential or network access.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Response {
    pub output: String,
    pub exit_code: u8,
}

/// Dispatch currently available credential-free commands for a tier.
#[must_use]
pub fn dispatch(mode: GmailMode, args: &[String]) -> Response {
    let binary = match mode {
        GmailMode::Reader => "noko-gmail-reader",
        GmailMode::Draft => "noko-gmail-draft",
        GmailMode::Sender => "noko-gmail-sender",
        GmailMode::Threads => "noko-gmail-threads",
        GmailMode::MessageBox => "noko-gmail-message-box",
    };
    match args {
        [arg] if arg == "--version" => Response {
            output: noko_buildinfo::format_version(binary),
            exit_code: 0,
        },
        [] => Response {
            output: format!("{binary}: use --help for usage"),
            exit_code: 0,
        },
        [arg] if arg == "--help" || arg == "-h" => Response {
            output: format!("{binary}\nUsage: {binary} --help | --version"),
            exit_code: 0,
        },
        [command, ..]
            if matches!(
                command.as_str(),
                "doctor" | "config" | "auth" | "cache" | "file" | "graphql" | "collect" | "digest"
            ) =>
        {
            Response {
                output: format!("{binary}: command is not yet available"),
                exit_code: 6,
            }
        }
        _ => Response {
            output: format!("{binary}: invalid arguments; use --help for usage"),
            exit_code: 2,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn help_and_version_are_credential_free_for_all_tiers() {
        for mode in [
            GmailMode::Reader,
            GmailMode::Draft,
            GmailMode::Sender,
            GmailMode::Threads,
            GmailMode::MessageBox,
        ] {
            for arg in ["--help", "--version"] {
                let result = dispatch(mode, &[arg.to_owned()]);
                assert_eq!(result.exit_code, 0);
                assert!(result.output.contains("noko-gmail-"));
                assert!(!result.output.to_ascii_lowercase().contains("gateway"));
            }
        }
    }

    #[test]
    fn unavailable_and_invalid_commands_fail_closed() {
        assert_eq!(
            dispatch(
                GmailMode::Reader,
                &["graphql".to_owned(), "query".to_owned()]
            )
            .exit_code,
            6
        );
        assert_eq!(
            dispatch(GmailMode::Reader, &["unknown".to_owned()]).exit_code,
            2
        );
    }
}
