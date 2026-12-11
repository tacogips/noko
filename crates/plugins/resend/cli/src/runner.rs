use std::collections::BTreeMap;

use bytes::Bytes;
use http::{Method, Request};
use noko_plugin_resend_core::transport::Network;
use tokio_util::sync::CancellationToken;

/// A command and its HTTP endpoint. Templates contain positional placeholders.
#[derive(Clone)]
pub struct Operation {
    pub name: &'static str,
    pub method: Method,
    pub path: &'static str,
}

/// Captured output deliberately has no Debug implementation, because responses
/// may contain credentials issued by the provider.
pub struct Output {
    pub stdout: String,
    pub stderr: String,
    pub code: i32,
}

fn failure(message: &str) -> Output {
    Output {
        stdout: String::new(),
        stderr: format!("{message}\n"),
        code: 2,
    }
}

/// Run a tier's command list using an immutable environment snapshot.
/// An unsafe provider response is suppressed and returns exit code 2.
pub async fn run(
    args: &[String],
    env: &BTreeMap<String, String>,
    operations: &[Operation],
) -> Output {
    run_with_body(args, env, operations, None).await
}

/// Run with an optional prebuilt upload body.
pub async fn run_with_body(
    args: &[String],
    env: &BTreeMap<String, String>,
    operations: &[Operation],
    override_body: Option<(Vec<u8>, String)>,
) -> Output {
    run_on(Network::Public, args, env, operations, override_body).await
}

/// [`run_with_body`] with a code-selected destination class for offline fixtures.
#[doc(hidden)]
pub async fn run_on(
    network: Network,
    args: &[String],
    env: &BTreeMap<String, String>,
    operations: &[Operation],
    override_body: Option<(Vec<u8>, String)>,
) -> Output {
    if args.is_empty() || matches!(args[0].as_str(), "--help" | "help" | "-h") {
        let group = args.get(1).map(String::as_str).unwrap_or("");
        let names = operations
            .iter()
            .filter(|op| op.name.starts_with(group))
            .map(|op| op.name)
            .collect::<Vec<_>>()
            .join("\n");
        return Output {
            stdout: format!("Resend commands:\n{names}\n"),
            stderr: String::new(),
            code: 0,
        };
    }
    if matches!(args[0].as_str(), "--version" | "-V" | "version") {
        return Output {
            stdout: format!("noko-resend {}\n", env!("CARGO_PKG_VERSION")),
            stderr: String::new(),
            code: 0,
        };
    }
    if args[0] == "commands" {
        return Output {
            stdout: format!(
                "{}\n",
                operations
                    .iter()
                    .map(|o| o.name)
                    .collect::<Vec<_>>()
                    .join("\n")
            ),
            stderr: String::new(),
            code: 0,
        };
    }
    if args[0] == "doctor" {
        return Output {
            stdout: "Resend CLI is available.\n".into(),
            stderr: String::new(),
            code: 0,
        };
    }
    let matched = operations
        .iter()
        .filter_map(|op| {
            let words: Vec<_> = op.name.split_whitespace().collect();
            (words.len() <= args.len() && words.iter().zip(args).all(|(a, b)| *a == b))
                .then_some((op, words.len()))
        })
        .max_by_key(|(_, count)| *count);
    let Some((op, used)) = matched else {
        let suggestions = operations
            .iter()
            .filter(|o| o.name.starts_with(&args[0]))
            .take(8)
            .map(|o| o.name)
            .collect::<Vec<_>>()
            .join(", ");
        return failure(&format!("Unknown command. Suggestions: {suggestions}"));
    };
    let mut positionals = Vec::new();
    let mut named = BTreeMap::new();
    let mut api_key = None;
    let mut api_key_env = None;
    let mut no_kinko = false;
    let mut redact_issued = false;
    let mut idempotency = None;
    let mut segment = None;
    let mut audience = None;
    let mut body = "{}";
    let mut seen_json = false;
    let mut index = used;
    while index < args.len() {
        match args[index].as_str() {
            "--no-kinko" => no_kinko = true,
            "--redact-issued" => redact_issued = true,
            "--api-key" | "--api-key-env" | "--idempotency-key" | "--json" | "--segment"
            | "--audience" | "--id" | "--identifier" | "--email-id" | "--attachment-id"
            | "--domain-id" | "--contact-id" | "--segment-id" | "--automation-id" | "--run-id" => {
                let flag = args[index].as_str();
                index += 1;
                let Some(value) = args.get(index) else {
                    return failure("Missing option value");
                };
                // An option value that looks like a flag means a value was
                // omitted; accepting it would let a later token be read
                // differently here than by the payload validator.
                if value.starts_with("--") {
                    return failure("Missing option value");
                }
                if flag == "--json" && seen_json {
                    return failure("Duplicate option");
                }
                seen_json |= flag == "--json";
                match flag {
                    "--api-key" => api_key = Some(value.as_str()),
                    "--api-key-env" => api_key_env = Some(value.as_str()),
                    "--idempotency-key" => idempotency = Some(value.as_str()),
                    "--segment" => segment = Some(value.as_str()),
                    "--audience" => audience = Some(value.as_str()),
                    "--json" => body = value,
                    _ => {
                        named.insert(&flag[2..], value.as_str());
                    }
                }
            }
            value if value.starts_with('-') => return failure("Unknown option"),
            value => positionals.push(value),
        }
        index += 1;
    }
    let mut path = op.path.to_owned();
    if segment.is_some() && audience.is_some() {
        return failure("Choose either segment or audience");
    }
    if let Some((kind, id)) = segment
        .map(|id| ("segments", id))
        .or_else(|| audience.map(|id| ("audiences", id)))
    {
        if !(op.name.starts_with("contacts ") && path.starts_with("contacts")) {
            return failure("Scope is only valid for contacts");
        }
        if kind == "segments" && path != "contacts" {
            return failure("Segment scope requires a contacts list");
        }
        let id: String = url::form_urlencoded::byte_serialize(id.as_bytes()).collect();
        path = format!("{kind}/{id}/{path}");
    }
    let mut positionals = positionals.into_iter();
    while let Some(start) = path.find('{') {
        let Some(end) = path[start..].find('}') else {
            return failure("Invalid operation template");
        };
        let name = &path[start + 1..start + end];
        let value = named.remove(name).or_else(|| positionals.next());
        let Some(value) = value else {
            return failure("Missing required argument");
        };
        let encoded: String = url::form_urlencoded::byte_serialize(value.as_bytes()).collect();
        path.replace_range(start..=start + end, &encoded);
    }
    if positionals.next().is_some() || !named.is_empty() {
        return failure("Unexpected argument");
    }
    if override_body.is_none() && serde_json::from_str::<serde_json::Value>(body).is_err() {
        return failure("Invalid JSON input");
    }
    let cancel = CancellationToken::new();
    let kinko = env
        .get("PATH")
        .and_then(|paths| {
            std::env::split_paths(paths)
                .filter(|dir| dir.is_absolute())
                .map(|dir| dir.join("kinko"))
                .find(|path| path.is_file())
        })
        .map(|path| {
            noko_kinko::KinkoClient::new(
                path,
                std::sync::Arc::new(noko_procrun::SystemProcessRunner),
            )
        });
    let key = match noko_plugin_resend_core::auth::resolve_key(
        api_key,
        env,
        api_key_env,
        no_kinko,
        kinko.as_ref(),
        cancel.clone(),
    )
    .await
    {
        Ok(key) => key,
        Err(_) => return failure("Unable to resolve API key"),
    };
    let Some(base) = noko_plugin_resend_core::auth::base_url(env) else {
        return failure("RESEND_BASE_URL must use https (or http on a loopback address)");
    };
    let uri = format!(
        "{}/{}",
        base.trim_end_matches('/'),
        path.trim_start_matches('/')
    );
    let (request_body, content_type) =
        override_body.unwrap_or_else(|| (body.as_bytes().to_vec(), "application/json".to_owned()));
    let mut builder = Request::builder()
        .method(op.method.clone())
        .uri(uri)
        .header("authorization", format!("Bearer {}", key.expose()))
        .header("content-type", content_type);
    if let Some(value) = idempotency {
        builder = builder.header("idempotency-key", value);
    }
    let request = match builder.body(Bytes::from(request_body)) {
        Ok(request) => request,
        Err(_) => return failure("Invalid request"),
    };
    let response = match noko_plugin_resend_core::transport::execute_on(
        network,
        request,
        &cancel,
        8 * 1024 * 1024,
    )
    .await
    {
        Ok(value) => value,
        Err(_) => return failure("Request failed"),
    };
    if !response.status.is_success() {
        return failure("Resend request failed");
    }
    let raw = match String::from_utf8(response.body) {
        Ok(value) => value,
        Err(_) => return failure("Invalid response"),
    };
    // Retain JSON as a RawResponse rather than normalizing provider fields. Keep
    // the original text when it has surrounding whitespace or is not JSON, so
    // existing provider responses still reach the redactor unchanged.
    let parsed = serde_json::from_str::<noko_plugin_resend_model::RawResponse>(&raw).ok();
    let response_text = parsed
        .as_deref()
        .map(serde_json::value::RawValue::get)
        .filter(|value| *value == raw)
        .unwrap_or(&raw);
    let result = match noko_plugin_resend_core::redact::stdout_json(
        response_text,
        Some(key.expose()),
        op.name,
        true,
        redact_issued,
    ) {
        Ok(result) => result,
        Err(_) => return failure("Response redaction failed"),
    };
    Output {
        stdout: format!("{result}\n"),
        stderr: String::new(),
        code: 0,
    }
}

#[cfg(test)]
mod tests {
    #[tokio::test]
    async fn short_version_matches_long_version() {
        let env = std::collections::BTreeMap::new();
        let short = super::run(&["-V".into()], &env, &[]).await;
        let long = super::run(&["--version".into()], &env, &[]).await;
        assert_eq!(short.code, long.code);
        assert_eq!(short.stdout, long.stdout);
        assert_eq!(short.stderr, long.stderr);
    }
}
