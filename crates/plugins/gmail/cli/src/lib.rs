#![forbid(unsafe_code)]
//! Tier-independent Gmail CLI and GraphQL execution.
pub mod catalog;
pub mod token;

use noko_plugin_gmail_core::{
    GmailMode,
    client::GmailHttpClient,
    context::{GmailCallContext, GmailPath},
};
use noko_tool_kit::{
    catalog::OperationKind,
    graphql::{Resolver, ResolverFuture, ResolverMap, Runtime, runtime::ResolverError},
};
use serde_json::{Map, Value};
use std::{io::Read, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

struct MessageResolver(Arc<GmailCallContext>);
impl Resolver for MessageResolver {
    fn resolve(&self, args: Map<String, Value>) -> ResolverFuture<'_> {
        Box::pin(async move {
            let id = args
                .get("id")
                .and_then(Value::as_str)
                .ok_or_else(|| ResolverError {
                    message: "Invalid message ID".into(),
                    published: true,
                })?;
            let path = GmailPath::new("messages")
                .and_then(|p| p.segment(id))
                .map_err(|_| ResolverError {
                    message: "Invalid message ID".into(),
                    published: true,
                })?;
            self.0
                .get_json(&path, &[("format", "metadata"), ("fields", "id,threadId,snippet")])
                .await
                .map(|value| serde_json::json!({"id": value.get("id"), "threadId": value.get("threadId"), "snippet": value.get("snippet")}))
                .map_err(|_| ResolverError {
                    message: "Gmail request failed".into(),
                    published: true,
                })
        })
    }
}
struct ReadResolver {
    context: Arc<GmailCallContext>,
    operation: &'static str,
}
impl Resolver for ReadResolver {
    fn resolve(&self, args: Map<String, Value>) -> ResolverFuture<'_> {
        Box::pin(async move {
            let invalid = || ResolverError {
                message: "Invalid read arguments".into(),
                published: true,
            };
            let mut path = GmailPath::new(match self.operation {
                "thread" | "threads" => "threads",
                "attachment" => "messages",
                name => name,
            })
            .map_err(|_| invalid())?;
            if self.operation == "thread" {
                let id = args.get("id").and_then(Value::as_str).ok_or_else(invalid)?;
                path = path
                    .segment(id)
                    .map_err(|_| invalid())?
                    .query("format", "metadata")
                    .query(
                        "fields",
                        "id,historyId,snippet,messages(id,threadId,snippet)",
                    );
            }
            if self.operation == "attachment" {
                let message_id = args
                    .get("messageId")
                    .and_then(Value::as_str)
                    .ok_or_else(invalid)?;
                let attachment_id = args.get("id").and_then(Value::as_str).ok_or_else(invalid)?;
                path = path
                    .segment(message_id)
                    .and_then(|p| p.segment("attachments"))
                    .and_then(|p| p.segment(attachment_id))
                    .map_err(|_| invalid())?;
            }
            if self.operation == "threads" {
                if let Some(first) = args.get("first").filter(|v| !v.is_null()) {
                    let n = first
                        .as_u64()
                        .filter(|n| (1..=100).contains(n))
                        .ok_or_else(invalid)?;
                    path = path.query("maxResults", &n.to_string());
                }
                for (arg, key) in [("after", "pageToken"), ("q", "q")] {
                    if let Some(value) = args.get(arg).filter(|v| !v.is_null()) {
                        let value = value
                            .as_str()
                            .filter(|s| s.len() <= 4096)
                            .ok_or_else(invalid)?;
                        path = path.query(key, value);
                    }
                }
            }
            self.context
                .get_json(&path, &[])
                .await
                .map(|mut value| {
                    if self.operation == "thread" {
                        let messages = value.get("messages").and_then(Value::as_array).map(|items| items.iter().map(|item| serde_json::json!({"id": item.get("id"), "threadId": item.get("threadId"), "snippet": item.get("snippet")})).collect::<Vec<_>>());
                        value = serde_json::json!({"id": value.get("id"), "historyId": value.get("historyId"), "snippet": value.get("snippet"), "messages": messages});
                    }
                    value
                })
                .map_err(|_| ResolverError {
                    message: "Gmail request failed".into(),
                    published: true,
                })
        })
    }
}
fn read_file(path: &str) -> Result<String, &'static str> {
    let file = std::fs::File::open(path).map_err(|_| "Cannot open request file")?;
    let mut bytes = Vec::new();
    file.take(262_145)
        .read_to_end(&mut bytes)
        .map_err(|_| "Cannot read request file")?;
    if bytes.len() > 262_144 {
        return Err("Request file is too large");
    }
    String::from_utf8(bytes).map_err(|_| "Request must be UTF-8")
}
/// Run a tier with resolver registrations supplied by the binary.
pub async fn run<F>(
    mode: GmailMode,
    args: &[String],
    env: &noko_tool_kit::EnvMap,
    register: F,
) -> (u8, String)
where
    F: FnOnce(&mut ResolverMap, Arc<GmailCallContext>),
{
    let name = match mode {
        GmailMode::Reader => "noko-gmail-reader",
        GmailMode::Draft => "noko-gmail-draft",
        GmailMode::Sender => "noko-gmail-sender",
        GmailMode::Threads => "noko-gmail-threads",
        GmailMode::MessageBox => "noko-gmail-message-box",
    };
    let full = catalog::catalog(None);
    let authorized = catalog::catalog(Some(mode));
    let parts: Vec<&str> = args.iter().map(String::as_str).collect();
    match parts.as_slice() {
        [] | ["--help" | "-h"] => {
            return (
                0,
                format!(
                    "{name}\nUsage: {name} doctor | config validate PATH | graphql query DOCUMENT [--variables JSON] | query-file PATH [--variables-file PATH] | schema | search TERM"
                ),
            );
        }
        ["--version"] => return (0, noko_buildinfo::format_version(name)),
        ["doctor"] => {
            if full.validate().is_empty() && authorized.validate().is_empty() {
                return (0, "Gmail operation catalog is valid".into());
            }
            return (6, "Gmail operation catalog is invalid".into());
        }
        ["config", "validate", path] => {
            let config = match read_file(path) {
                Ok(config) => config,
                Err(message) => return (2, message.into()),
            };
            return match noko_plugin_gmail_core::config::parse_config(&config) {
                Ok(_) => (0, "Configuration syntax is valid".into()),
                Err(error) => (2, error.to_string()),
            };
        }
        ["graphql", "schema"] => return (0, authorized.sdl()),
        ["graphql", "search", term] => {
            return (
                0,
                authorized
                    .operations
                    .iter()
                    .filter(|op| op.name.to_lowercase().contains(&term.to_lowercase()))
                    .map(|op| op.name.as_str())
                    .collect::<Vec<_>>()
                    .join("\n"),
            );
        }
        _ => (),
    }
    let (source, vars) = match parts.as_slice() {
        ["graphql", "query", doc] => (Ok((*doc).to_owned()), Ok("{}".to_owned())),
        ["graphql", "query", doc, "--variables", vars] if !vars.starts_with("--") => {
            (Ok((*doc).to_owned()), Ok((*vars).to_owned()))
        }
        ["graphql", "query-file", file] => (read_file(file), Ok("{}".to_owned())),
        ["graphql", "query-file", file, "--variables-file", vars] if !vars.starts_with("--") => {
            (read_file(file), read_file(vars))
        }
        _ => return (2, "Invalid arguments; use --help for usage".into()),
    };
    let (Ok(source), Ok(vars)) = (source, vars) else {
        return (2, "Could not read request".into());
    };
    let Ok(vars) = serde_json::from_str::<Map<String, Value>>(&vars) else {
        return (2, "Variables must be a JSON object".into());
    };
    let mut policy = noko_plugin_gmail_core::preflight::RootPolicy::new();
    for operation in &full.operations {
        let key = (operation.kind, operation.name.clone());
        let kind = if operation.kind == OperationKind::Query
            && matches!(
                operation.name.as_str(),
                "message" | "profile" | "labels" | "thread" | "threads" | "attachment"
            ) {
            noko_plugin_gmail_core::GmailOpKind::ReadQuery
        } else if catalog::catalog(Some(GmailMode::Draft))
            .operation(operation.kind, &operation.name)
            .is_some()
        {
            noko_plugin_gmail_core::GmailOpKind::DraftMutation
        } else if catalog::catalog(Some(GmailMode::Sender))
            .operation(operation.kind, &operation.name)
            .is_some()
        {
            noko_plugin_gmail_core::GmailOpKind::SendMutation
        } else if catalog::catalog(Some(GmailMode::Threads))
            .operation(operation.kind, &operation.name)
            .is_some()
        {
            noko_plugin_gmail_core::GmailOpKind::MailboxMutation
        } else {
            noko_plugin_gmail_core::GmailOpKind::IngestMutation
        };
        policy.insert(key, kind);
    }
    let prepared = match noko_plugin_gmail_core::preflight::prepare(
        &source,
        vars,
        &full,
        &policy,
        mode,
        |doc, _| Ok(doc.fields.len().saturating_mul(2)),
    ) {
        Ok(prepared) => prepared,
        Err(err) => {
            return (
                if err.code == "CAPABILITY_DENIED" {
                    5
                } else {
                    2
                },
                format!("{}: {}", err.code, err.message),
            );
        }
    };
    let cancel = CancellationToken::new();
    let token = match token::token(env, mode, cancel.clone()).await {
        Ok(token) => token,
        Err(_) => return (3, "Gmail authentication required".into()),
    };
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    redactor.register_exact_secret(token.as_str());
    #[cfg(feature = "test-support")]
    let context = if let Some(origin) = env.get("NOKO_GMAIL_TEST_API_ORIGIN") {
        if noko_httpx::validate_endpoint(origin).is_err() {
            return (2, "Invalid test origin".into());
        }
        match GmailCallContext::with_loopback(origin, Duration::from_secs(30), token, cancel, 0) {
            Ok(ctx) => ctx,
            Err(_) => return (2, "Invalid test origin".into()),
        }
    } else {
        GmailCallContext::new(
            GmailHttpClient::new(Duration::from_secs(30)),
            token,
            cancel,
            0,
        )
    };
    #[cfg(not(feature = "test-support"))]
    let context = GmailCallContext::new(
        GmailHttpClient::new(Duration::from_secs(30)),
        token,
        cancel,
        0,
    );
    let context = Arc::new(context);
    let mut resolvers = ResolverMap::new();
    resolvers.insert(
        (OperationKind::Query, "message".into()),
        Arc::new(MessageResolver(context.clone())),
    );
    for operation in ["profile", "labels", "thread", "threads", "attachment"] {
        resolvers.insert(
            (OperationKind::Query, operation.into()),
            Arc::new(ReadResolver {
                context: context.clone(),
                operation,
            }),
        );
    }
    register(&mut resolvers, context);
    let runtime = match Runtime::new(full, authorized, resolvers) {
        Ok(runtime) => runtime,
        Err(_) => return (6, "Could not initialize Gmail operations".into()),
    };
    let mut result = runtime.execute(&source, prepared.variables()).await;
    if let Some(data) = &mut result.data {
        data.sort_all_objects();
    }
    let status = u8::try_from(result.exit_code).unwrap_or(6);
    match serde_json::to_string(&result) {
        Ok(output) => scrub_output(&output, status, &redactor),
        Err(_) => (6, "Could not serialize result".into()),
    }
}

fn scrub_output(output: &str, status: u8, redactor: &noko_redact::Redactor) -> (u8, String) {
    match redactor.scrub_json_response(output) {
        Ok(output) => (status, output),
        Err(_) => (2, safe_redaction_failure(redactor).into()),
    }
}

fn safe_redaction_failure(redactor: &noko_redact::Redactor) -> &'static str {
    // A static diagnostic can itself contain a short registered credential.
    for message in [
        "Gmail response redaction failed",
        "Unable to safely produce output",
        "!",
        "?",
    ] {
        if redactor
            .scrub_response(message)
            .is_ok_and(|clean| clean == message)
        {
            return message;
        }
    }
    // There is only one active token, so two distinct single-byte messages
    // cannot both match it. This branch is unreachable for the configured redactor.
    "?"
}

#[cfg(test)]
mod tests {
    use super::*;

    proptest::proptest! {
        #[test]
        fn generated_output_scrubs_overlap_adjacency_repetition_and_scalars(part in "[a-z]{3,8}") {
            let secret = format!("{part}{part}");
            let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
            redactor.register_exact_secret(&secret);
            let input = serde_json::json!({"value": format!("before {part}{part}{part} {secret}{secret} after")}).to_string();
            let (status, output) = scrub_output(&input, 0, &redactor);
            proptest::prop_assert_eq!(status, 0);
            proptest::prop_assert!(!output.contains(&secret));
            proptest::prop_assert!(output.contains("[REDACTED]"));
            for scalar in ["null", "0", "1"] {
                let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
                redactor.register_exact_secret(scalar);
                let input = serde_json::json!({"value": format!("before {scalar}{scalar} after")}).to_string();
                let (status, output) = scrub_output(&input, 0, &redactor);
                proptest::prop_assert_eq!(status, 0);
                proptest::prop_assert!(!output.contains(scalar));
                let bare = format!(r#"{{"value":{scalar}}}"#);
                let (status, output) = scrub_output(&bare, 0, &redactor);
                proptest::prop_assert_eq!(status, 2);
                proptest::prop_assert!(!output.contains(scalar));
            }
        }
    }

    #[cfg(feature = "test-support")]
    #[tokio::test]
    async fn provider_response_cannot_echo_active_access_token() {
        use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
                "id": "message-1", "snippet": "before synthetic-token after"
            })))
            .mount(&server)
            .await;
        let mut env = noko_tool_kit::EnvMap::new();
        env.insert("NOKO_GMAIL_ACCESS_TOKEN".into(), "synthetic-token".into());
        env.insert("NOKO_GMAIL_TEST_API_ORIGIN".into(), server.uri());
        let args = [
            "graphql".into(),
            "query".into(),
            "{ message(id: \"abc\") }".into(),
        ];
        let (status, output) = run(GmailMode::Reader, &args, &env, |_, _| {}).await;
        assert_eq!(status, 0, "{output}");
        assert!(!output.contains("synthetic-token"));
        assert!(output.contains("[REDACTED]"));
    }

    #[test]
    fn redaction_failure_message_does_not_echo_short_tokens() {
        for token in ["G", "a", "!", "?"] {
            let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
            redactor.register_exact_secret(token);
            let message = super::safe_redaction_failure(&redactor);
            assert!(!message.contains(token));
            assert!(!message.is_empty());
        }
    }

    #[test]
    fn marker_secret_causes_typed_redaction_failure() {
        let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
        redactor.register_exact_secret("REDACTED");
        assert!(
            redactor
                .scrub_json_response(r#"{"value":"REDACTED"}"#)
                .is_err()
        );
    }

    #[tokio::test]
    async fn doctor_and_config_validation_need_no_credentials() {
        let env = noko_tool_kit::EnvMap::new();
        let (status, _) = run(GmailMode::Reader, &["doctor".into()], &env, |_, _| {}).await;
        assert_eq!(status, 0);
        let file = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(file.path(), "[section]\nkey = true\n").unwrap();
        let args = vec![
            "config".into(),
            "validate".into(),
            file.path().to_string_lossy().into_owned(),
        ];
        let (status, _) = run(GmailMode::Reader, &args, &env, |_, _| {}).await;
        assert_eq!(status, 0);
        std::fs::write(file.path(), "invalid").unwrap();
        let (status, _) = run(GmailMode::Reader, &args, &env, |_, _| {}).await;
        assert_eq!(status, 2);
    }

    #[tokio::test]
    async fn authorization_precedes_credentials() {
        let env = noko_tool_kit::EnvMap::new();
        let args = ["graphql", "query", "mutation { sendDraft(id: \"x\") }"]
            .into_iter()
            .map(str::to_owned)
            .collect::<Vec<_>>();
        let (status, message) = run(GmailMode::Reader, &args, &env, |_, _| {}).await;
        assert_eq!(status, 5);
        assert!(message.contains("CAPABILITY_DENIED"));
    }

    #[tokio::test]
    async fn flag_shaped_variable_values_are_rejected_before_use() {
        let env = noko_tool_kit::EnvMap::new();
        for mode in [
            GmailMode::Reader,
            GmailMode::Draft,
            GmailMode::Sender,
            GmailMode::Threads,
            GmailMode::MessageBox,
        ] {
            for args in [
                vec![
                    "graphql",
                    "query",
                    "{ profile { emailAddress } }",
                    "--variables",
                    "--help",
                ],
                vec![
                    "graphql",
                    "query-file",
                    "unused",
                    "--variables-file",
                    "--help",
                ],
            ] {
                let args = args.into_iter().map(str::to_owned).collect::<Vec<_>>();
                let (status, message) = run(mode, &args, &env, |_, _| {}).await;
                assert_eq!(status, 2);
                assert!(message.contains("Invalid arguments"));
            }
        }
    }

    #[tokio::test]
    async fn malformed_documents_precede_credentials() {
        let env = noko_tool_kit::EnvMap::new();
        let args = ["graphql", "query", "{ unknown }"]
            .into_iter()
            .map(str::to_owned)
            .collect::<Vec<_>>();
        let (status, _) = run(GmailMode::Reader, &args, &env, |_, _| {}).await;
        assert_eq!(status, 2);
    }
}
