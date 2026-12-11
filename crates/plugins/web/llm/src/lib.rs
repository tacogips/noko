#![forbid(unsafe_code)]
//! LLM response extraction and bounded command/HTTP adapters.

pub mod acp;

use bytes::Bytes;
use noko_procrun::{CommandSpec, ProcessRunner, SystemProcessRunner};
use serde_json::Value;
use std::{error::Error, path::Path};
use tokio_util::sync::CancellationToken;
use url::Url;

/// Extract the first complete JSON value from a response, including fenced output.
/// Returns `None` for all inputs without a valid JSON payload.
pub fn extract_json_payload(input: &str) -> Option<Value> {
    if let Ok(value) = serde_json::from_str(input.trim()) {
        return Some(value);
    }
    for (index, ch) in input.char_indices() {
        if !matches!(ch, '{' | '[') {
            continue;
        }
        let mut values = serde_json::Deserializer::from_str(&input[index..]).into_iter::<Value>();
        if let Some(Ok(value)) = values.next() {
            return Some(value);
        }
    }
    None
}

/// Invoke an absolute executable with argv and explicitly supplied environment.
pub async fn command(
    path: &Path,
    args: &[String],
    environment: &[(String, String)],
    prompt: &str,
    cancel: CancellationToken,
) -> Result<Value, Box<dyn Error + Send + Sync>> {
    command_with_timeout(
        path,
        args,
        environment,
        prompt,
        cancel,
        chrono::Duration::seconds(120),
    )
    .await
}

async fn command_with_timeout(
    path: &Path,
    args: &[String],
    environment: &[(String, String)],
    prompt: &str,
    cancel: CancellationToken,
    timeout: chrono::Duration,
) -> Result<Value, Box<dyn Error + Send + Sync>> {
    let text = command_output(path, args, environment, prompt, cancel, timeout).await?;
    extract_json_payload(&text).ok_or_else(|| {
        std::io::Error::new(std::io::ErrorKind::InvalidData, "LLM returned no JSON").into()
    })
}

/// Invoke the default agent client and extract its streamed ACP message text.
pub async fn agent_client(
    path: &Path,
    args: &[String],
    environment: &[(String, String)],
    prompt: &str,
    cancel: CancellationToken,
) -> Result<Value, Box<dyn Error + Send + Sync>> {
    let output = command_output(
        path,
        args,
        environment,
        prompt,
        cancel,
        chrono::Duration::seconds(120),
    )
    .await?;
    let mut text = String::new();
    for line in output.lines() {
        let Ok(frame) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if frame
            .pointer("/params/update/sessionUpdate")
            .and_then(Value::as_str)
            == Some("agent_message_chunk")
            && let Some(chunk) = frame
                .pointer("/params/update/content/text")
                .and_then(Value::as_str)
        {
            text.push_str(chunk);
        }
    }
    extract_json_payload(&text).ok_or_else(|| {
        std::io::Error::new(std::io::ErrorKind::InvalidData, "agent returned no JSON").into()
    })
}

async fn command_output(
    path: &Path,
    args: &[String],
    environment: &[(String, String)],
    prompt: &str,
    cancel: CancellationToken,
    timeout: chrono::Duration,
) -> Result<String, Box<dyn Error + Send + Sync>> {
    let mut spec = CommandSpec::new(path);
    spec.args = args.to_vec();
    spec.env = environment.to_vec();
    spec.inherit_env = false;
    spec.stdin = Some(prompt.as_bytes().to_vec());
    spec.deadline = Some(chrono::Utc::now() + timeout);
    spec.stdout_limit = Some(8 * 1024 * 1024);
    spec.stderr_limit = Some(1024 * 1024);
    let output = SystemProcessRunner.run(spec, cancel).await?;
    if output.exit_code != 0 || output.truncated {
        return Err(std::io::Error::other("LLM command failed or exceeded output limit").into());
    }
    Ok(String::from_utf8(output.stdout)?)
}

/// Send JSON to an HTTP LLM endpoint using the public-web transport.
pub async fn http(endpoint: &Url, body: &Value) -> Result<Value, Box<dyn Error + Send + Sync>> {
    http_authorized(endpoint, body, None).await
}

/// Send a bounded, authenticated request without exposing credentials in errors.
pub async fn http_authorized(
    endpoint: &Url,
    body: &Value,
    secret: Option<&str>,
) -> Result<Value, Box<dyn Error + Send + Sync>> {
    http_authorized_with(
        endpoint,
        body,
        secret,
        std::time::Duration::from_secs(120),
        noko_plugin_web_core::transport::send_public,
    )
    .await
}

async fn http_authorized_with<'a, F, Fut>(
    endpoint: &'a Url,
    body: &Value,
    secret: Option<&str>,
    deadline: std::time::Duration,
    send: F,
) -> Result<Value, Box<dyn Error + Send + Sync>>
where
    F: FnOnce(&'a Url, http::Request<Bytes>, usize) -> Fut,
    Fut: Future<Output = Result<http::Response<Vec<u8>>, Box<dyn Error + Send + Sync>>>,
{
    tokio::time::timeout(deadline, http_with_secret(endpoint, body, secret, send))
        .await
        .map_err(|_| std::io::Error::other("LLM HTTP request timed out"))?
}

#[cfg(test)]
async fn http_with<'a, F, Fut>(
    endpoint: &'a Url,
    body: &Value,
    send: F,
) -> Result<Value, Box<dyn Error + Send + Sync>>
where
    F: FnOnce(&'a Url, http::Request<Bytes>, usize) -> Fut,
    Fut: Future<Output = Result<http::Response<Vec<u8>>, Box<dyn Error + Send + Sync>>>,
{
    http_with_secret(endpoint, body, None, send).await
}

async fn http_with_secret<'a, F, Fut>(
    endpoint: &'a Url,
    body: &Value,
    secret: Option<&str>,
    send: F,
) -> Result<Value, Box<dyn Error + Send + Sync>>
where
    F: FnOnce(&'a Url, http::Request<Bytes>, usize) -> Fut,
    Fut: Future<Output = Result<http::Response<Vec<u8>>, Box<dyn Error + Send + Sync>>>,
{
    let mut builder = http::Request::builder()
        .method(http::Method::POST)
        .header(http::header::CONTENT_TYPE, "application/json");
    if let Some(secret) = secret {
        builder = builder.header(http::header::AUTHORIZATION, format!("Bearer {secret}"));
    }
    let mut body = body.clone();
    body.sort_all_objects();
    let request = builder.body(Bytes::from(serde_json::to_vec(&body)?))?;
    let response = send(endpoint, request, 8 * 1024 * 1024).await?;
    if !response.status().is_success() {
        return Err(std::io::Error::other("LLM HTTP request failed").into());
    }
    let text = std::str::from_utf8(response.body())?;
    let envelope: Value = serde_json::from_str(text)
        .map_err(|_| std::io::Error::other("LLM HTTP response is invalid"))?;
    let content = envelope
        .pointer("/choices/0/message/content")
        .and_then(Value::as_str)
        .ok_or_else(|| std::io::Error::other("LLM HTTP response has no content"))?;
    let mut value = extract_json_payload(content).ok_or_else(|| {
        std::io::Error::new(std::io::ErrorKind::InvalidData, "LLM returned no JSON")
    })?;
    value.sort_all_objects();
    if let Some(secret) = secret {
        let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
        redactor.register_exact_secret(secret);
        let output = redactor.scrub_json_response(&serde_json::to_string(&value)?)?;
        Ok(serde_json::from_str(&output)?)
    } else {
        Ok(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    #[test]
    fn extracts_fenced_nested_json_and_large_numbers() {
        let value =
            extract_json_payload("answer: ```json\n{\"id\":9007199254740993,\"nested\":[1]}\n```")
                .unwrap();
        assert_eq!(value["id"].as_u64(), Some(9007199254740993));
        assert!(extract_json_payload("no payload").is_none());
    }
    proptest! {
        #[test]
        fn extraction_never_panics(s in ".*") { let _ = extract_json_payload(&s); }
    }
}

#[cfg(all(test, unix))]
mod adapter_tests {
    use super::*;
    #[tokio::test]
    async fn command_reads_output_without_inherited_environment() {
        let args = vec!["-c".to_owned(), "printf '{\"answer\":42}'".to_owned()];
        let value = command(
            Path::new("/bin/sh"),
            &args,
            &[],
            "",
            CancellationToken::new(),
        )
        .await
        .unwrap();
        assert_eq!(value["answer"], 42);
    }
    #[tokio::test]
    async fn command_deadline_stops_a_slow_process() {
        let start = std::time::Instant::now();
        let result = command_with_timeout(
            Path::new("/bin/sleep"),
            &["5".into()],
            &[],
            "",
            CancellationToken::new(),
            chrono::Duration::milliseconds(50),
        )
        .await;
        assert!(result.is_err());
        assert!(start.elapsed() < std::time::Duration::from_secs(3));
    }
    #[tokio::test]
    async fn acp_negotiates_and_collects_response() {
        let script = r#"read a
printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":1}}'
read a
printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"sessionId":"s"}}'
read a
printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\"answer\":42}"}}}}'
printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}'
"#;
        let args = vec!["-c".to_owned(), script.to_owned()];
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(5),
            acp::run(
                Path::new("/bin/sh"),
                &args,
                &[],
                Path::new("/"),
                "hello",
                CancellationToken::new(),
            ),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(result["answer"], 42);
    }
}

#[cfg(test)]
mod http_tests;
