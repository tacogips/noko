//! Manager control commands backed by the local GraphQL schema.
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    commands::{Invocation, Parsed, UsageError},
    composition::{Composition, session_store::LocalSessionStore},
};
use std::{collections::BTreeMap, future::Future, path::Path, pin::Pin};
use tokio_util::sync::CancellationToken;

struct ManagerCommand {
    action: String,
    options: BTreeMap<String, String>,
    target: Option<String>,
}

struct MissingTarget {
    action: String,
}

impl Invocation for MissingTarget {
    fn execute<'a>(
        self: Box<Self>,
        _ctx: &'a Composition,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let target = if self.action == "send-manager-message" {
                "a persisted session id"
            } else {
                "a target"
            };
            let mut output = serde_json::json!({
                "command": self.action,
                "error": format!("graphql {} requires {target}", self.action),
                "exitCode": 1,
                "scope": "graphql"
            });
            output.sort_all_objects();
            println!("{output}");
            ExitStatus::Failure
        })
    }
}

struct ManagerHelp {
    top: TopLevel,
    action: String,
}

impl Invocation for ManagerHelp {
    fn execute<'a>(
        self: Box<Self>,
        _ctx: &'a Composition,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let options = match self.action.as_str() {
                "manager-session" => "--session-store --output",
                "send-manager-message" => {
                    "--workflow --execution --message --message-file --actions --attachments --idempotency-key --manager-session-id --manager-node-exec-id --session-store --output"
                }
                _ => {
                    "--workflow --execution --communication-id --reason --idempotency-key --manager-session-id --session-store --output"
                }
            };
            let target = if self.action == "manager-session" {
                " <manager-session-id>"
            } else {
                ""
            };
            println!(
                "Usage: noko {} {}{target} [options]\nOptions: {options}",
                self.top.name(),
                self.action
            );
            ExitStatus::Success
        })
    }
}

pub(super) fn parse(top: TopLevel, action: &str, args: &[String]) -> Parsed {
    if args
        .first()
        .is_some_and(|arg| matches!(arg.as_str(), "--help" | "-h"))
    {
        return Ok(Box::new(ManagerHelp {
            top,
            action: action.into(),
        }));
    }
    if args.is_empty()
        && matches!(
            action,
            "send-manager-message" | "retry-communication" | "retry-communication-delivery"
        )
    {
        return Ok(Box::new(MissingTarget {
            action: action.into(),
        }));
    }
    let mut options = BTreeMap::new();
    let mut target = None;
    let mut it = args.iter();
    while let Some(arg) = it.next() {
        if arg.starts_with('-') {
            let allowed = match action {
                "manager-session" => matches!(arg.as_str(), "--session-store" | "--output"),
                "send-manager-message" => matches!(
                    arg.as_str(),
                    "--workflow"
                        | "--execution"
                        | "--message"
                        | "--message-file"
                        | "--actions"
                        | "--attachments"
                        | "--idempotency-key"
                        | "--manager-session-id"
                        | "--manager-node-exec-id"
                        | "--session-store"
                        | "--output"
                ),
                _ => matches!(
                    arg.as_str(),
                    "--workflow"
                        | "--execution"
                        | "--communication-id"
                        | "--reason"
                        | "--idempotency-key"
                        | "--manager-session-id"
                        | "--session-store"
                        | "--output"
                ),
            };
            if !allowed {
                return Err(UsageError(format!("unknown option: {arg}")));
            }
            let value = it
                .next()
                .filter(|v| arg == "--message" || !v.starts_with("--"))
                .ok_or_else(|| UsageError(format!("missing value for {arg}")))?;
            if options.insert(arg.clone(), value.clone()).is_some() {
                return Err(UsageError(format!("duplicate option: {arg}")));
            }
        } else if target.replace(arg.clone()).is_some() {
            return Err(UsageError("too many arguments".into()));
        }
    }
    if options
        .get("--output")
        .is_some_and(|v| !matches!(v.as_str(), "json" | "text"))
    {
        return Err(UsageError("output must be json or text".into()));
    }
    if action == "manager-session" {
        if target.is_none() {
            return Err(UsageError("missing manager session id".into()));
        }
    } else {
        for key in ["--workflow", "--execution"] {
            if !options.contains_key(key) {
                return Err(UsageError(format!("missing {key}")));
            }
        }
        if action == "send-manager-message" {
            if target.is_some()
                || options.contains_key("--message") == options.contains_key("--message-file")
            {
                return Err(UsageError(
                    "specify exactly one of --message or --message-file".into(),
                ));
            }
        } else if target.is_none() == !options.contains_key("--communication-id") {
            return Err(UsageError("specify one communication id".into()));
        }
    }
    Ok(Box::new(ManagerCommand {
        action: action.into(),
        options,
        target,
    }))
}

impl Invocation for ManagerCommand {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move { self.run(ctx).await })
    }
}

impl ManagerCommand {
    async fn run(&self, ctx: &Composition) -> ExitStatus {
        match self.execute_inner(ctx).await {
            Ok(value) => {
                if self.options.get("--output").is_some_and(|v| v == "text") {
                    if let Some(fields) = value.as_object() {
                        for (key, value) in fields {
                            println!("{key}: {value}");
                        }
                    } else {
                        println!("{value}");
                    }
                } else {
                    println!("{value}");
                }
                ExitStatus::Success
            }
            Err(error) => {
                eprintln!("{error}");
                ExitStatus::Failure
            }
        }
    }

    async fn execute_inner(&self, ctx: &Composition) -> Result<serde_json::Value, String> {
        noko_fsafe::ensure_private_dir(&ctx.app_root, &Default::default())
            .map_err(|e| e.to_string())?;
        let store =
            LocalSessionStore::open(self.options.get("--session-store").map(Path::new), ctx)
                .map_err(|e| e.to_string())?;
        let mut input = serde_json::Map::new();
        for (option, field) in [
            ("--workflow", "workflowId"),
            ("--execution", "workflowExecutionId"),
            ("--idempotency-key", "idempotencyKey"),
            ("--manager-session-id", "managerSessionId"),
            ("--manager-node-exec-id", "managerNodeExecId"),
            ("--reason", "reason"),
        ] {
            if let Some(value) = self.options.get(option) {
                input.insert(field.into(), value.clone().into());
            }
        }
        if let Some(value) = self.options.get("--message") {
            input.insert("message".into(), value.clone().into());
        }
        if let Some(path) = self.options.get("--message-file") {
            input.insert(
                "message".into(),
                std::fs::read_to_string(path)
                    .map_err(|e| format!("cannot read message file: {e}"))?
                    .into(),
            );
        }
        for (option, field) in [("--actions", "actions"), ("--attachments", "attachments")] {
            if let Some(value) = self.options.get(option) {
                let content = if let Some(path) = value.strip_prefix('@') {
                    std::fs::read_to_string(path)
                        .map_err(|e| format!("cannot read {option}: {e}"))?
                } else {
                    value.clone()
                };
                input.insert(
                    field.into(),
                    serde_json::from_str(&content).map_err(|e| format!("invalid {option}: {e}"))?,
                );
            }
        }
        let (field, query, variables) = match self.action.as_str() {
            "manager-session" => (
                "managerSession",
                "query($id: String) { managerSession(managerSessionId: $id) { session messages } }",
                serde_json::json!({"id": self.target}),
            ),
            "send-manager-message" => (
                "sendManagerMessage",
                "mutation($input: SendManagerMessageInput!) { sendManagerMessage(input: $input) { accepted managerMessageId parsedIntent { kind } createdCommunicationIds queuedNodeIds rejectionReason workflowId workflowExecutionId managerSessionId } }",
                serde_json::json!({"input": input}),
            ),
            action => {
                input.insert(
                    "communicationId".into(),
                    self.target
                        .as_ref()
                        .or_else(|| self.options.get("--communication-id"))
                        .cloned()
                        .unwrap_or_default()
                        .into(),
                );
                if action == "replay-communication" {
                    (
                        "replayCommunication",
                        "mutation($input: ReplayCommunicationInput!) { replayCommunication(input: $input) { sourceCommunicationId workflowExecutionId replayedCommunicationId status } }",
                        serde_json::json!({"input": input}),
                    )
                } else {
                    (
                        "retryCommunicationDelivery",
                        "mutation($input: RetryCommunicationDeliveryInput!) { retryCommunicationDelivery(input: $input) { communicationId activeDeliveryAttemptId status } }",
                        serde_json::json!({"input": input}),
                    )
                }
            }
        };
        let schema =
            super::schema::build_schema(ctx, &store, true, ctx.cwd.clone(), "default".into())
                .await?;
        let response =
            super::schema::execute_request(&schema, query.into(), None, variables, None).await;
        let result = serde_json::to_value(response).map_err(|e| e.to_string())?;
        if let Some(error) = result["errors"]
            .as_array()
            .and_then(|errors| errors.first())
        {
            let code = error["extensions"]["code"]
                .as_str()
                .unwrap_or("GRAPHQL_ERROR");
            let message = error["message"]
                .as_str()
                .unwrap_or("GraphQL request failed");
            return Err(format!("{code}:{message}"));
        }
        let value = result["data"][field].clone();
        if field == "managerSession" && value.is_null() {
            return Err("SESSION_NOT_FOUND:Session not found".into());
        }
        Ok(value)
    }
}
