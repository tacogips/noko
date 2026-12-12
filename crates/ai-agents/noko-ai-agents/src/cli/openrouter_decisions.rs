use super::CliIo;
use crate::{
    core::{EnvMap, SecretString},
    driver::httpturn::StreamingHttpTransport,
    utilities::openrouter_decisions::{
        self, ClientConfig, DecisionsError, DecisionsRequest, ExtractionRequest,
    },
};
use noko_clock::SystemClock;
use std::{collections::HashMap, sync::Arc};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio_util::sync::CancellationToken;

const MAX_INPUT: u64 = 32 * 1024 * 1024;

fn sort_usage(usage: &mut openrouter_decisions::Usage) {
    if let Some(value) = &mut usage.input_tokens_details {
        value.sort_all_objects();
    }
    if let Some(value) = &mut usage.cost_details {
        value.sort_all_objects();
    }
}

pub(super) async fn run(
    values: &HashMap<String, String>,
    env: EnvMap,
    mut io: CliIo,
    cancel: CancellationToken,
    transport: Arc<dyn StreamingHttpTransport>,
) -> i32 {
    let allowed = [
        "provider",
        "request-stdin",
        "route",
        "test-loopback",
        "base-url",
        "api-key-env",
    ];
    let route = values
        .get("route")
        .map(String::as_str)
        .unwrap_or("decisions");
    if values.get("provider").map(String::as_str) != Some("openrouter")
        || values.get("request-stdin").map(String::as_str) != Some("true")
        || values.keys().any(|key| !allowed.contains(&key.as_str()))
        || values.get("test-loopback").is_some_and(|v| v != "true")
        || !matches!(route, "decisions" | "extractions")
    {
        let _ = io.stderr.write_all(b"UsageError: use --provider openrouter --request-stdin true with typed options only\n").await;
        return 2;
    }
    if let Some(base) = values.get("base-url") {
        let Ok(url) = url::Url::parse(base) else {
            let _ = io
                .stderr
                .write_all(b"UsageError: invalid provider endpoint\n")
                .await;
            return 2;
        };
        if url.scheme() == "http" && values.get("test-loopback").map(String::as_str) != Some("true")
        {
            let _ = io
                .stderr
                .write_all(b"UsageError: HTTP loopback requires --test-loopback true\n")
                .await;
            return 2;
        }
        if values.contains_key("test-loopback")
            && !(url.scheme() == "http"
                && match url.host() {
                    Some(url::Host::Domain(host)) => host == "localhost",
                    Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
                    Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
                    None => false,
                })
        {
            let _ = io
                .stderr
                .write_all(b"UsageError: test endpoint must be HTTP loopback\n")
                .await;
            return 2;
        }
    } else if values.contains_key("test-loopback") {
        let _ = io
            .stderr
            .write_all(b"UsageError: test loopback requires --base-url\n")
            .await;
        return 2;
    }
    let mut bytes = Vec::new();
    if io
        .stdin
        .take(MAX_INPUT + 1)
        .read_to_end(&mut bytes)
        .await
        .is_err()
        || bytes.len() as u64 > MAX_INPUT
    {
        let _ = io
            .stderr
            .write_all(b"UsageError: invalid or oversized typed request\n")
            .await;
        return 2;
    }
    let key_name = values
        .get("api-key-env")
        .map(String::as_str)
        .unwrap_or("OPENROUTER_API_KEY");
    let Some(key) = env.get(key_name).filter(|key| !key.is_empty()) else {
        let _ = io.stderr.write_all(b"missing credential\n").await;
        return 1;
    };
    let mut config = ClientConfig::new(SecretString::new(key.clone()));
    if let Some(base) = values.get("base-url") {
        config.base_url.clone_from(base);
    }
    config.allow_loopback_http = values.contains_key("test-loopback");
    let result = if route == "decisions" {
        let Ok(request) = serde_json::from_slice::<DecisionsRequest>(&bytes) else {
            let _ = io
                .stderr
                .write_all(b"UsageError: invalid typed request\n")
                .await;
            return 2;
        };
        openrouter_decisions::evaluate(request, &config, transport.as_ref(), &SystemClock, &cancel)
            .await
            .and_then(|mut v| {
                for answer in v.answers.values_mut() {
                    if let openrouter_decisions::Answer::Score {
                        legend: Some(legend),
                        ..
                    } = answer
                    {
                        for value in legend.values_mut() {
                            value.sort_all_objects();
                        }
                    }
                }
                sort_usage(&mut v.usage);
                serde_json::to_string(&v).map_err(|_| {
                    DecisionsError::Protocol(openrouter_decisions::AnswerViolation::Decode)
                })
            })
    } else {
        let Ok(request) = serde_json::from_slice::<ExtractionRequest>(&bytes) else {
            let _ = io
                .stderr
                .write_all(b"UsageError: invalid typed request\n")
                .await;
            return 2;
        };
        openrouter_decisions::extract(request, &config, transport.as_ref(), &SystemClock, &cancel)
            .await
            .and_then(|mut v| {
                sort_usage(&mut v.usage);
                serde_json::to_string(&v).map_err(|_| {
                    DecisionsError::Protocol(openrouter_decisions::AnswerViolation::Decode)
                })
            })
    };
    match result {
        Ok(output) => {
            let _ = io.stdout.write_all(format!("{output}\n").as_bytes()).await;
            0
        }
        Err(DecisionsError::Refused { keys }) => {
            let _ = io
                .stderr
                .write_all(format!("refused: {}\n", keys.join(", ")).as_bytes())
                .await;
            1
        }
        Err(error) => {
            let _ = io.stderr.write_all(format!("{error}\n").as_bytes()).await;
            1
        }
    }
}
