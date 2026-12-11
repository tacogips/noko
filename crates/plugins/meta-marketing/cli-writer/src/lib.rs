#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use noko_plugin_meta_core::{GraphPath, validate_json};
use noko_plugin_meta_write::MutationPlan;
use std::path::Path;

mod brokered;

/// Result of parsing and executing a writer command.
#[derive(Debug, Eq, PartialEq)]
pub struct CommandResult {
    pub exit_code: u8,
    pub message: &'static str,
}
const DENIED: CommandResult = CommandResult {
    exit_code: 6,
    message: r#"{"ok":false,"error":"policyDenied"}"#,
};
const INVALID: CommandResult = CommandResult {
    exit_code: 2,
    message: r#"{"ok":false,"error":"invalidArgument"}"#,
};

/// Handle direct application denial and offline plan creation without credentials.
#[must_use]
pub fn run(args: &[String]) -> CommandResult {
    run_with_token(args, || None)
}

/// Execute a command using a lazily resolved access token for brokered apply.
#[must_use]
pub fn run_with_token(args: &[String], token: impl FnOnce() -> Option<String>) -> CommandResult {
    if args.first().is_some_and(|v| v == "plan") && args.get(1).is_some_and(|v| v == "apply") {
        return brokered::run(&args[2..], token, false);
    }
    if args.first().is_some_and(|v| v == "plan") && args.get(1).is_some_and(|v| v == "reconcile") {
        return brokered::run(&args[2..], token, true);
    }
    let direct_post =
        args.first().is_some_and(|v| v == "graph") && args.get(1).is_some_and(|v| v == "post");
    if direct_post
        && (args.windows(2).any(|w| w[0] == "--apply" && w[1] == "true")
            || args.iter().any(|v| v == "--apply=true"))
    {
        return DENIED;
    }
    if !direct_post {
        return INVALID;
    }
    let options = &args[2..];
    let (pairs, trailing) = options.as_chunks::<2>();
    if !trailing.is_empty() {
        return INVALID;
    }
    let mut account = None;
    let mut operation = None;
    let mut body = None;
    let mut output = None;
    for [key, value] in pairs {
        if value.starts_with("--") {
            return INVALID;
        }
        let slot = match key.as_str() {
            "--account" => &mut account,
            "--path" => &mut operation,
            "--body" => &mut body,
            "--plan-out" => &mut output,
            _ => return INVALID,
        };
        if slot.replace(value.as_str()).is_some() {
            return INVALID;
        }
    }
    let (Some(account), Some(operation), Some(body), Some(output)) =
        (account, operation, body, output)
    else {
        return INVALID;
    };
    let Ok(_graph_path) = GraphPath::parse(operation) else {
        return INVALID;
    };
    if account.is_empty() || validate_json(body.as_bytes()).is_err() {
        return INVALID;
    }
    let now = match std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH) {
        Ok(value) => value.as_secs(),
        Err(_) => return INVALID,
    };
    let plan = MutationPlan::new(account.into(), operation.into(), body.into(), now);
    let path = Path::new(output);
    let Some(name) = path.file_name().and_then(|v| v.to_str()) else {
        return INVALID;
    };
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let Ok(root) = noko_fsafe::Root::open(parent, true, None) else {
        return INVALID;
    };
    let Ok(bytes) = serde_json::to_vec(&plan) else {
        return INVALID;
    };
    if root.write_atomic(name, &bytes, 0o600).is_err() {
        return INVALID;
    }
    CommandResult {
        exit_code: 0,
        message: r#"{"ok":true}"#,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn flag_shaped_values_are_rejected_for_plan_commands() {
        let dir = tempfile::tempdir().unwrap();
        let plan = dir.path().join("plan.json");
        let args = [
            "graph",
            "post",
            "--account",
            "--other",
            "--path",
            "act_1/campaigns",
            "--body",
            "{}",
            "--plan-out",
            plan.to_str().unwrap(),
        ]
        .into_iter()
        .map(str::to_owned)
        .collect::<Vec<_>>();
        assert_eq!(run(&args), INVALID);
        assert!(!plan.exists());
        for args in [
            vec!["plan", "apply", "--plan", "--other"],
            vec!["plan", "reconcile", "--plan", "--other"],
        ] {
            let args = args.into_iter().map(str::to_owned).collect::<Vec<_>>();
            assert_eq!(run(&args), INVALID);
        }
    }
    #[test]
    fn direct_apply_is_denied_before_other_work() {
        for args in [
            vec!["graph", "post", "--apply", "true"],
            vec!["graph", "post", "--apply=true"],
        ] {
            let args: Vec<String> = args.into_iter().map(String::from).collect();
            assert_eq!(run(&args), DENIED);
        }
    }
    #[test]
    fn offline_plan_is_written_and_bound_to_request() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().canonicalize().unwrap().join("plan.json");
        let args = vec![
            "graph".to_owned(),
            "post".into(),
            "--account".into(),
            "act_1".into(),
            "--path".into(),
            "act_1/campaigns".into(),
            "--body".into(),
            "{}".into(),
            "--plan-out".into(),
            path.to_string_lossy().into_owned(),
        ];
        assert_eq!(run(&args).exit_code, 0);
        let plan: MutationPlan = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
        assert!(plan.is_valid("act_1", plan.created_at));
        assert_eq!(plan.operation, "act_1/campaigns");
    }
    #[test]
    fn offline_plan_accepts_object_and_unprefixed_account_paths() {
        let dir = tempfile::tempdir().unwrap();
        for (index, (account, operation)) in [
            ("123", "123"),
            ("123", "123/insights"),
            ("act_1", "123"),
            ("acct", "act_1/campaigns"),
        ]
        .into_iter()
        .enumerate()
        {
            let output = dir
                .path()
                .canonicalize()
                .unwrap()
                .join(format!("plan-{index}.json"));
            let args = [
                "graph",
                "post",
                "--account",
                account,
                "--path",
                operation,
                "--body",
                "{}",
                "--plan-out",
                output.to_str().unwrap(),
            ]
            .map(str::to_owned);
            assert_eq!(run(&args).exit_code, 0);
            let plan: MutationPlan =
                serde_json::from_slice(&std::fs::read(output).unwrap()).unwrap();
            assert_eq!(plan.operation, operation);
            assert_eq!(plan.ad_account, account);
        }
    }
    #[test]
    fn unsupported_commands_fail_closed() {
        assert_eq!(run(&[]).exit_code, 2);
    }
}
