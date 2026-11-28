#![forbid(unsafe_code)]
//! Tier-neutral command parsing and local authorization.
use noko_plugin_gdocs_core::{DocProduct, DocRole, catalog};
use noko_tool_kit::EnvMap;

#[derive(Debug, PartialEq, Eq)]
pub struct Response {
    pub output: String,
    pub exit_code: i32,
}

/// Process command input without reading the process environment or contacting a provider.
#[must_use]
pub fn run(product: DocProduct, role: DocRole, args: &[String], _env: &EnvMap) -> Response {
    let fail = |code: &str, exit_code| Response {
        output: code.to_owned(),
        exit_code,
    };
    if args.is_empty() || args[0] == "--help" {
        return Response {
            output: format!(
                "Google Documents commands:\n{}",
                catalog::commands(product, role).join("\n")
            ),
            exit_code: 0,
        };
    }
    if args[0] == "--version" {
        return Response {
            output: env!("CARGO_PKG_VERSION").to_owned(),
            exit_code: 0,
        };
    }
    if args.len() < 2 {
        return fail("INVALID_ARGUMENT", 2);
    }
    let command = format!("{} {}", args[0], args[1]);
    if let Err(error) = catalog::authorize_command(product, role, &command) {
        return fail(error.as_str(), error.exit_code());
    }
    let mut dry_run = false;
    let mut index = 2;
    while index < args.len() {
        let Some(name) = args[index].strip_prefix("--") else {
            return fail("INVALID_ARGUMENT", 2);
        };
        if !catalog::flags(&command).contains(&name) {
            return fail("INVALID_ARGUMENT", 2);
        }
        let boolean = [
            "acknowledge-broad-access",
            "acknowledge-permanent-delete",
            "confirm-clear",
            "dry-run",
            "keep-forever",
            "overwrite",
            "page-all",
            "publish",
        ]
        .contains(&name);
        if name == "dry-run" {
            dry_run = true;
        }
        index += 1;
        if !boolean {
            if index >= args.len() || args[index].starts_with("--") {
                return fail("INVALID_ARGUMENT", 2);
            }
            index += 1;
        }
    }
    if dry_run {
        return Response {
            output: serde_json::json!({"dryRun": true, "command": command}).to_string(),
            exit_code: 0,
        };
    }
    fail("AUTH_REQUIRED", 4)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn forbidden_commands_fail_before_any_provider() {
        let args = vec!["document".into(), "get".into()];
        let response = run(DocProduct::Docs, DocRole::Writer, &args, &EnvMap::new());
        assert_eq!(response.output, "FORBIDDEN_COMMAND");
        assert_eq!(response.exit_code, 2);
    }
    #[test]
    fn dry_run_is_local_and_checks_flags() {
        let args = vec!["files".into(), "list".into(), "--dry-run".into()];
        let response = run(DocProduct::Drive, DocRole::Reader, &args, &EnvMap::new());
        assert_eq!(response.exit_code, 0);
        assert!(response.output.contains("dryRun"));
    }
}
