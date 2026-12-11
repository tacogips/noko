use super::CliIo;
use crate::{
    core::EnvMap,
    driver::httpturn::StreamingHttpTransport,
    utilities::typesafe::{self, ImageAsset, Question, Request},
};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde::Deserialize;
use serde_json::Value;
use std::{
    collections::{BTreeMap, HashMap},
    sync::Arc,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio_util::sync::CancellationToken;

const MAX_INPUT: u64 = 32 * 1024 * 1024;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct TypedInput {
    model: String,
    state: Value,
    #[serde(deserialize_with = "typesafe::unique_map")]
    questions: BTreeMap<String, Question>,
    #[serde(default, deserialize_with = "typesafe::unique_map")]
    assets: BTreeMap<String, InputAsset>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct InputAsset {
    format: String,
    data_base64: String,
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
        "test-loopback",
        "base-url",
        "api-key-env",
    ];
    if values.get("provider").map(String::as_str) != Some("typesafe")
        || values.get("request-stdin").map(String::as_str) != Some("true")
        || values.keys().any(|key| !allowed.contains(&key.as_str()))
        || values.get("test-loopback").is_some_and(|v| v != "true")
    {
        let _ = io.stderr.write_all(b"UsageError: use --provider typesafe --request-stdin true with typed options only\n").await;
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
    let Ok(input) = serde_json::from_slice::<TypedInput>(&bytes) else {
        let _ = io
            .stderr
            .write_all(b"UsageError: invalid typed request\n")
            .await;
        return 2;
    };
    let assets = input
        .assets
        .into_iter()
        .map(|(id, asset)| {
            STANDARD.decode(asset.data_base64).map(|bytes| {
                (
                    id,
                    ImageAsset {
                        format: asset.format,
                        bytes,
                    },
                )
            })
        })
        .collect::<Result<BTreeMap<_, _>, _>>();
    let Ok(assets) = assets else {
        let _ = io
            .stderr
            .write_all(b"UsageError: invalid image encoding\n")
            .await;
        return 2;
    };
    let request = Request {
        model: input.model,
        state: input.state,
        questions: input.questions,
        assets,
        env,
        api_key_env: values.get("api-key-env").cloned(),
        base_url: values.get("base-url").cloned(),
    };
    let result = typesafe::evaluate(request, transport.as_ref(), &cancel)
        .await
        .map(|mut result| {
            for answer in result.answers.values_mut() {
                if let typesafe::Answer::Score { legend, .. } = answer {
                    for value in legend.values_mut() {
                        value.sort_all_objects();
                    }
                }
            }
            result
        });
    match result {
        Ok(result) => match serde_json::to_string(&result) {
            Ok(output) => {
                let _ = io.stdout.write_all(format!("{output}\n").as_bytes()).await;
                0
            }
            Err(_) => {
                let _ = io.stderr.write_all(b"invalid TypeSafe result\n").await;
                1
            }
        },
        Err(error) => {
            let _ = io.stderr.write_all(format!("{error}\n").as_bytes()).await;
            1
        }
    }
}
