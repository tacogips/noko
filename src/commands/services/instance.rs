//! Instance and environment commands.
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    commands::{Invocation, Parsed, UsageError},
    composition::{
        Composition,
        execution::resolve,
        instances::{client, profile, remote, store},
    },
};
use noko_cliargs::{Scanner, Token};
use noko_registry::catalog::WorkflowScope;
use noko_workflow::instance::configuration::{Configuration, Definition};
use serde_json::{Map, Value, json};
use std::{
    collections::BTreeMap,
    future::Future,
    io::Read,
    path::{Path, PathBuf},
    pin::Pin,
};
use tokio_util::sync::CancellationToken;

struct Command {
    family: &'static str,
    op: String,
    identity: Option<String>,
    options: BTreeMap<String, Vec<String>>,
    flags: Vec<String>,
    help: bool,
}

pub(crate) fn parse(top: TopLevel, argv: &[String]) -> Parsed {
    let family = if top == TopLevel::Environment {
        "environment"
    } else {
        "instance"
    };
    let mut scanner = Scanner::new(argv);
    let mut positionals = Vec::new();
    let mut options: BTreeMap<String, Vec<String>> = BTreeMap::new();
    let mut flags = Vec::new();
    let mut help = false;
    while let Some(token) = scanner.next_token() {
        let (name, value) = match token {
            Token::Positional(v) => {
                positionals.push(v);
                continue;
            }
            Token::LongFlag(name) if name == "help" => {
                help = true;
                continue;
            }
            Token::LongFlag(name)
                if matches!(
                    name.as_str(),
                    "wait" | "allow-overlap" | "interrupt-running" | "wait-idle"
                ) =>
            {
                flags.push(name);
                continue;
            }
            Token::LongFlag(name) => {
                let value = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                (name, value)
            }
            Token::AttachedValue { flag, value } if !value.is_empty() => (flag, value),
            _ => return Err(UsageError("invalid option".into())),
        };
        if !matches!(
            name.as_str(),
            "workflow"
                | "scope"
                | "instance-scope"
                | "variables"
                | "node-patch"
                | "env"
                | "env-file"
                | "display-name"
                | "workflow-definition-dir"
                | "working-dir"
                | "cwd"
                | "profile"
                | "output"
                | "reason"
                | "timeout-seconds"
                | "poll-interval-seconds"
                | "limit"
                | "session"
                | "instance"
                | "server"
                | "auth-token-file"
        ) {
            return Err(UsageError(format!("unknown option --{name}")));
        }
        if name != "env" && options.contains_key(&name) {
            return Err(UsageError(format!("duplicate option --{name}")));
        }
        if matches!(name.as_str(), "variables" | "node-patch") {
            let parsed: Value = serde_json::from_str(&value)
                .map_err(|_| UsageError(format!("--{name} requires a JSON object")))?;
            if !parsed.is_object() {
                return Err(UsageError(format!("--{name} requires a JSON object")));
            }
        }
        if name == "output" && !matches!(value.as_str(), "json" | "jsonl" | "text" | "table") {
            return Err(UsageError("invalid output format".into()));
        }
        if matches!(name.as_str(), "scope" | "instance-scope")
            && !matches!(value.as_str(), "project" | "user" | "all")
        {
            return Err(UsageError("invalid scope".into()));
        }
        if name == "profile" && !profile::validate(&value) {
            return Err(UsageError("invalid profile".into()));
        }
        if name == "server" && remote::endpoint(&value).is_err() {
            return Err(UsageError("invalid server URL".into()));
        }
        if name == "reason" && (value.is_empty() || value.len() > 512) {
            return Err(UsageError("invalid --reason".into()));
        }
        if matches!(
            name.as_str(),
            "timeout-seconds" | "poll-interval-seconds" | "limit"
        ) && (value.is_empty()
            || !value.bytes().all(|b| b.is_ascii_digit())
            || value.parse::<u64>().ok().is_none_or(|v| {
                v == 0
                    || v > match name.as_str() {
                        "limit" => 100,
                        "poll-interval-seconds" => 60,
                        _ => 86400,
                    }
            }))
        {
            return Err(UsageError(format!("invalid --{name}")));
        }
        options.entry(name).or_default().push(value);
    }
    let op = positionals.first().cloned().unwrap_or_default();
    if !help
        && !(if family == "instance" {
            matches!(
                op.as_str(),
                "list"
                    | "show"
                    | "create"
                    | "update"
                    | "remove"
                    | "reload"
                    | "run"
                    | "executions"
                    | "cancel"
            )
        } else {
            matches!(op.as_str(), "status" | "reload")
        })
    {
        return Err(UsageError("unknown operation".into()));
    }
    if positionals.len() > 2
        || (family == "instance" && !help && op != "list" && positionals.len() != 2)
        || (family == "environment" && positionals.len() > 1)
    {
        return Err(UsageError("expected an instance identity".into()));
    }
    if family == "instance"
        && matches!(op.as_str(), "create" | "update" | "remove")
        && ["scope", "instance-scope"]
            .iter()
            .any(|key| options.get(*key).is_some_and(|values| values[0] == "all"))
    {
        return Err(UsageError(
            "--scope all is not valid for this operation".into(),
        ));
    }
    if flags.iter().any(|flag| flag == "allow-overlap") && (family != "instance" || op != "run") {
        return Err(UsageError("--allow-overlap is only valid on run".into()));
    }
    Ok(Box::new(Command {
        family,
        op,
        identity: positionals.get(1).cloned(),
        options,
        flags,
        help,
    }))
}
pub(crate) fn help(top: TopLevel) -> &'static str {
    if top == TopLevel::Environment {
        "Usage: noko environment {status|reload} [--instance ID] [--profile PROFILE] [--server URL] [--auth-token-file FILE] [--output json]"
    } else {
        "Usage: noko instance {list|show|create|update|remove|reload|run|executions|cancel} [identity] [options]\n  --workflow --scope --instance-scope --variables --node-patch --env --env-file --display-name --workflow-definition-dir --working-dir --cwd --profile --server --auth-token-file --output\n  --reason --interrupt-running --wait-idle --timeout-seconds --wait --poll-interval-seconds --allow-overlap --limit --session"
    }
}
impl Command {
    fn option(&self, key: &str) -> Option<&str> {
        self.options
            .get(key)
            .and_then(|v| v.first())
            .map(String::as_str)
    }
    fn scope(&self) -> &str {
        self.option("instance-scope")
            .or_else(|| {
                if matches!(self.op.as_str(), "create" | "update") {
                    None
                } else {
                    self.option("scope")
                }
            })
            .unwrap_or("project")
    }
    fn cwd(&self, ctx: &Composition) -> PathBuf {
        self.option("cwd")
            .map_or_else(|| ctx.cwd.clone(), |path| ctx.cwd.join(path))
    }
    fn args(&self, ctx: &Composition) -> Value {
        let mut args = Map::new();
        if let Some(identity) = &self.identity {
            args.insert("identity".into(), json!(identity));
        }
        for (key, values) in &self.options {
            if matches!(key.as_str(), "server" | "auth-token-file") {
                continue;
            }
            let camel = key
                .split('-')
                .enumerate()
                .map(|(i, p)| {
                    if i == 0 {
                        p.to_owned()
                    } else {
                        let mut c = p.chars();
                        c.next().map_or(String::new(), |first| {
                            first.to_uppercase().collect::<String>() + c.as_str()
                        })
                    }
                })
                .collect::<String>();
            let value = match key.as_str() {
                "variables" => serde_json::from_str(&values[0]).unwrap_or(Value::Null),
                "timeout-seconds" | "poll-interval-seconds" | "limit" => {
                    json!(values[0].parse::<u64>().unwrap_or_default())
                }
                _ => json!(values[0]),
            };
            args.insert(camel, value);
        }
        for flag in &self.flags {
            let key = match flag.as_str() {
                "allow-overlap" => "allowOverlap",
                "interrupt-running" => "interruptRunning",
                "wait-idle" => "waitIdle",
                _ => flag,
            };
            args.insert(key.into(), json!(true));
        }
        args.insert("cwd".into(), json!(self.cwd(ctx)));
        Value::Object(args)
    }
    fn run_local(&self, ctx: &Composition) -> Result<Value, String> {
        let cwd_buf = self.cwd(ctx);
        let cwd = cwd_buf.as_path();
        let scope = self.scope();
        match self.op.as_str() {
            "list" => {
                let mut entries = store::list(&ctx.home, cwd, scope)?;
                if let Some(workflow) = self.option("workflow") {
                    entries.retain(|d| d.workflow_id == workflow);
                }
                Ok(Value::Array(entries.iter().map(redacted).collect()))
            }
            "show" => Ok(redacted(&store::get(
                &ctx.home,
                cwd,
                self.identity.as_deref().unwrap_or_default(),
                scope,
            )?)),
            "remove" => {
                let id = self.identity.as_deref().unwrap_or_default();
                store::modify(&ctx.home, cwd, id, scope, None, |old| {
                    old.ok_or("instance not found")?;
                    Ok(None)
                })?;
                Ok(json!({"identity":id,"removed":true}))
            }
            "create" | "update" => {
                let id = self.identity.as_deref().unwrap_or_default();
                let workflow = self.option("workflow");
                let definition_dir = self.option("workflow-definition-dir").map(Path::new);
                if let Some(reference) = workflow {
                    let workflow_scope = match self.option("scope") {
                        Some("user") => WorkflowScope::User,
                        Some("project") => WorkflowScope::Project,
                        _ => WorkflowScope::Auto,
                    };
                    resolve::resolve(
                        resolve::classify(reference, definition_dir, cwd),
                        cwd,
                        &ctx.app_root,
                        workflow_scope,
                    )
                    .map_err(|e| e.to_string())?;
                }
                let mut patch = Configuration::default();
                if let Some(v) = self.option("working-dir") {
                    patch.working_directory = Some(v.into());
                }
                if let Some(v) = self.option("variables") {
                    patch.default_variables =
                        serde_json::from_str(v).map_err(|_| "invalid variables")?;
                }
                if let Some(v) = self.option("node-patch") {
                    patch.node_patches =
                        serde_json::from_str(v).map_err(|_| "invalid node patch")?;
                }
                if let Some(path) = self.option("env-file") {
                    const MAX_ENV_FILE_BYTES: u64 = 1024 * 1024;
                    let file = std::fs::File::open(cwd.join(path))
                        .map_err(|e| format!("cannot read env file: {e}"))?;
                    let mut bytes = Vec::new();
                    file.take(MAX_ENV_FILE_BYTES + 1)
                        .read_to_end(&mut bytes)
                        .map_err(|e| format!("cannot read env file: {e}"))?;
                    if bytes.len() as u64 > MAX_ENV_FILE_BYTES {
                        return Err("env file exceeds size limit".into());
                    }
                    let contents =
                        String::from_utf8(bytes).map_err(|_| "env file must be UTF-8")?;
                    for line in contents
                        .lines()
                        .map(str::trim)
                        .filter(|s| !s.is_empty() && !s.starts_with('#'))
                    {
                        insert_env(&mut patch.environment_variables, line)?;
                    }
                }
                if let Some(values) = self.options.get("env") {
                    for value in values {
                        insert_env(&mut patch.environment_variables, value)?;
                    }
                }
                let definition =
                    store::modify(&ctx.home, cwd, id, scope, self.option("scope"), |old| {
                        if self.op == "create" && old.is_some() {
                            return Err("instance already exists".into());
                        }
                        if self.op == "update" && old.is_none() {
                            return Err("instance not found".into());
                        }
                        let mut def = match old {
                            Some(def) => def,
                            None => Definition {
                                identity: id.into(),
                                workflow_id: workflow.ok_or("--workflow is required")?.into(),
                                source_identity: None,
                                display_name: None,
                                configuration: Configuration::default(),
                            },
                        };
                        if let Some(w) = workflow {
                            def.workflow_id = if let Some(dir) = definition_dir {
                                cwd.join(dir).join(w).to_string_lossy().into_owned()
                            } else if Path::new(w).exists() || w.contains('/') {
                                cwd.join(w).to_string_lossy().into_owned()
                            } else {
                                w.into()
                            };
                        }
                        if let Some(name) = self.option("display-name") {
                            def.display_name = Some(name.into());
                        }
                        def.configuration = def.configuration.merge(&patch);
                        Ok(Some(def))
                    })?
                    .ok_or("instance not found")?;
                Ok(redacted(&definition))
            }
            _ => Err("invalid operation".into()),
        }
    }
}
fn insert_env(env: &mut BTreeMap<String, String>, raw: &str) -> Result<(), String> {
    let (key, value) = raw
        .split_once('=')
        .ok_or("environment entry requires NAME=VALUE")?;
    if key.is_empty() || !key.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_') {
        return Err("invalid environment name".into());
    }
    env.insert(key.into(), value.into());
    Ok(())
}
fn redacted(def: &Definition) -> Value {
    let mut value = serde_json::to_value(def).unwrap_or(Value::Null);
    if let Some(config) = value
        .get_mut("configuration")
        .and_then(Value::as_object_mut)
    {
        config.insert(
            "environmentVariables".into(),
            json!(
                def.configuration
                    .environment_variables
                    .keys()
                    .collect::<Vec<_>>()
            ),
        );
        config.remove("environmentFilePath");
    }
    value
}
impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            if self.help {
                println!(
                    "{}",
                    help(if self.family == "instance" {
                        TopLevel::Instance
                    } else {
                        TopLevel::Environment
                    })
                );
                return ExitStatus::Success;
            }
            let selected_profile = match profile::resolve(&ctx.app_root, self.option("profile")) {
                Ok(profile) => profile,
                Err(error) => {
                    eprintln!("{error}");
                    return ExitStatus::Failure;
                }
            };
            let result = if let Some(server) = self.option("server") {
                remote::request(
                    server,
                    self.option("auth-token-file").map(Path::new),
                    &selected_profile,
                    &format!("{}.{}", self.family, self.op),
                    &self.args(ctx),
                    &cancel,
                )
                .await
            } else if self.family == "instance"
                && matches!(
                    self.op.as_str(),
                    "list" | "show" | "create" | "update" | "remove"
                )
            {
                let root = (selected_profile != "default")
                    .then(|| profile::root(&ctx.app_root, &selected_profile));
                profile::scope(root, async { self.run_local(ctx) }).await
            } else {
                let root = (selected_profile != "default")
                    .then(|| profile::root(&ctx.app_root, &selected_profile));
                let found = profile::scope(root, async {
                    if self.family == "instance" {
                        store::get(
                            &ctx.home,
                            &self.cwd(ctx),
                            self.identity.as_deref().unwrap_or_default(),
                            self.option("instance-scope").unwrap_or("all"),
                        )?;
                    }
                    Ok::<(), String>(())
                })
                .await;
                match found {
                    Ok(()) => {
                        client::request(
                            &profile::root(&ctx.app_root, &selected_profile),
                            &format!("{}.{}", self.family, self.op),
                            &self.args(ctx),
                            &cancel,
                        )
                        .await
                    }
                    Err(error) => Err(error),
                }
            };
            match result {
                Ok(mut value) => {
                    if !matches!(self.option("output"), Some("text" | "table")) {
                        value.sort_all_objects();
                    }
                    if self.option("output") == Some("jsonl") {
                        if let Some(values) = value.as_array() {
                            for v in values {
                                println!("{v}");
                            }
                        } else {
                            println!("{value}");
                        }
                    } else if matches!(self.option("output"), Some("text" | "table")) {
                        print_human(&value, 0);
                    } else if self.family == "instance"
                        && self.op == "list"
                        && self.option("output") == Some("json")
                    {
                        println!("{}", json!({"instances": value}));
                    } else {
                        println!("{value}");
                    }
                    if self.family == "instance"
                        && self.op == "run"
                        && self.flags.iter().any(|f| f == "wait")
                    {
                        wait_exit_status(&value)
                    } else {
                        ExitStatus::Success
                    }
                }
                Err(error) => {
                    eprintln!(
                        "{}",
                        if error == "instance not found" {
                            "instance_not_found"
                        } else {
                            &error
                        }
                    );
                    ExitStatus::Failure
                }
            }
        })
    }
}

fn print_human(value: &Value, indent: usize) {
    let prefix = " ".repeat(indent);
    match value {
        Value::Object(fields) => {
            for (key, value) in fields {
                if value.is_object() || value.is_array() {
                    println!("{prefix}{key}:");
                    print_human(value, indent + 2);
                } else {
                    println!("{prefix}{key}: {}", human_scalar(value));
                }
            }
        }
        Value::Array(items) => {
            for item in items {
                if item.is_object() || item.is_array() {
                    println!("{prefix}-");
                    print_human(item, indent + 2);
                } else {
                    println!("{prefix}- {}", human_scalar(item));
                }
            }
        }
        _ => println!("{prefix}{}", human_scalar(value)),
    }
}

fn human_scalar(value: &Value) -> String {
    value
        .as_str()
        .map_or_else(|| value.to_string(), str::to_owned)
}

fn wait_exit_status(value: &Value) -> ExitStatus {
    value
        .get("exitCode")
        .and_then(Value::as_i64)
        .and_then(|code| i32::try_from(code).ok())
        .map_or(ExitStatus::Failure, ExitStatus::child)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn poll_interval_is_forwarded_as_numeric_control_argument() {
        let command = Command {
            family: "instance",
            op: "run".into(),
            identity: Some("item".into()),
            options: BTreeMap::from([("poll-interval-seconds".into(), vec!["7".into()])]),
            flags: vec!["wait".into()],
            help: false,
        };
        let ctx = Composition {
            parity_overrides: Default::default(),
            env: Default::default(),
            home: PathBuf::from("/"),
            cwd: PathBuf::from("/"),
            app_root: PathBuf::from("/"),
            executable: PathBuf::from("/"),
        };
        let args = command.args(&ctx);
        assert_eq!(args["pollIntervalSeconds"], json!(7));
        assert_eq!(args["wait"], json!(true));
    }

    #[test]
    fn wait_preserves_suspended_and_failure_exit_codes() {
        assert_eq!(
            wait_exit_status(&json!({"exitCode": 5})),
            ExitStatus::HandoverSuspended
        );
        assert_eq!(
            wait_exit_status(&json!({"exitCode": 1})),
            ExitStatus::Failure
        );
        assert_eq!(
            wait_exit_status(&json!({"exitCode": 0})),
            ExitStatus::Success
        );
        assert_eq!(wait_exit_status(&json!({})), ExitStatus::Failure);
    }

    #[test]
    fn rejects_invalid_profiles_and_non_integer_limits() {
        for (top, args) in [
            (TopLevel::Instance, vec!["list", "--profile", "../other"]),
            (
                TopLevel::Instance,
                vec!["run", "item", "--server", "http://example.test"],
            ),
            (
                TopLevel::Instance,
                vec!["executions", "item", "--limit", "101"],
            ),
            (
                TopLevel::Instance,
                vec!["run", "item", "--poll-interval-seconds", "61"],
            ),
            (
                TopLevel::Instance,
                vec!["run", "item", "--timeout-seconds", "86401"],
            ),
            (
                TopLevel::Instance,
                vec!["reload", "item", "--allow-overlap"],
            ),
            (
                TopLevel::Environment,
                vec!["status", "--profile", "bad/profile"],
            ),
            (
                TopLevel::Instance,
                vec!["run", "item", "--timeout-seconds", "0.5"],
            ),
            (
                TopLevel::Instance,
                vec!["run", "item", "--poll-interval-seconds", "-1"],
            ),
            (
                TopLevel::Instance,
                vec!["executions", "item", "--limit", "1e2"],
            ),
            (
                TopLevel::Instance,
                vec!["executions", "item", "--limit", "0"],
            ),
        ] {
            assert!(
                parse(
                    top,
                    &args.into_iter().map(str::to_owned).collect::<Vec<_>>()
                )
                .is_err()
            );
        }
        assert!(
            parse(
                TopLevel::Environment,
                &["status".into(), "--profile".into(), "default".into()]
            )
            .is_ok()
        );
    }
}
