#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks;
use base64::{Engine as _, engine::general_purpose::STANDARD};
use noko_plugin_webhooky_core::{Config, StreamOptions};
use noko_plugin_webhooky_verify::{
    SignatureProfile, SignedMessage, VerifyInput, verify_and_record, verify_signature,
};
use std::{
    collections::BTreeMap,
    io::{self, Read},
    path::PathBuf,
    time::{SystemTime, UNIX_EPOCH},
};
use tokio_util::sync::CancellationToken;

pub type EnvMap = BTreeMap<String, String>;
const HELP: &str = "Usage: noko-webhooky <stream|verify|dedupe-key> [options]\nstream --fetch-uuid ID [--no-reconnect] [--query-credentials] [--max-records N]\nverify --source-id ID --profile svix-v1|timestamp-body-v1 --timestamp SECONDS --signature BASE64 [--delivery-id ID] [--replay-store PATH|--no-replay-check]\ndedupe-key --source-id ID --timestamp SECONDS --payload JSON\n";
fn value<'a>(args: &'a [String], key: &str) -> Option<&'a str> {
    args.windows(2)
        .find(|w| w[0] == key && !w[1].starts_with("--"))
        .map(|w| w[1].as_str())
}
fn required<'a>(args: &'a [String], key: &str) -> Result<&'a str, String> {
    value(args, key).ok_or_else(|| format!("missing {key}"))
}
fn has(args: &[String], key: &str) -> bool {
    args.iter().any(|a| a == key)
}

fn is_version(args: &[String]) -> bool {
    has(args, "--version") || has(args, "-V")
}

#[cfg(test)]
mod version_regression_tests {
    #[tokio::test]
    async fn short_and_long_version_succeed() {
        let env = super::EnvMap::new();
        assert_eq!(super::run(&["-V".into()], &env).await, 0);
        assert_eq!(super::run(&["--version".into()], &env).await, 0);
    }
}

/// Execute a CLI invocation with an explicit environment map.
pub async fn run(args: &[String], env: &EnvMap) -> i32 {
    if args.is_empty() || has(args, "--help") || has(args, "-h") {
        print!("{HELP}");
        return 0;
    }
    if is_version(args) {
        println!("noko-webhooky {}", env!("CARGO_PKG_VERSION"));
        return 0;
    }
    match execute(args, env).await {
        Ok(()) => 0,
        Err((code, message)) => {
            let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
            for key in [
                "WEBHOOKY_API_KEY",
                "WEBHOOKY_API_SECRET",
                "WEBHOOKY_VERIFY_SECRET",
            ] {
                if let Some(secret) = env.get(key) {
                    redactor.register_secret(secret.clone());
                }
            }
            match redactor.scrub_response(&message) {
                Ok(safe) => {
                    eprintln!("{safe}");
                    code
                }
                Err(_) => {
                    eprintln!("REDACTION_FAILURE");
                    2
                }
            }
        }
    }
}
async fn execute(args: &[String], env: &EnvMap) -> Result<(), (i32, String)> {
    let bad = |s: String| (2, s);
    match args[0].as_str() {
        "dedupe-key" => {
            let source = required(args, "--source-id").map_err(bad)?;
            let t = required(args, "--timestamp")
                .map_err(bad)?
                .parse::<i64>()
                .map_err(|_| bad("invalid timestamp".into()))?;
            let payload = required(args, "--payload").map_err(bad)?;
            let key = cli_dedupe_key(source, t, payload)
                .map_err(|_| bad("invalid JSON payload".into()))?;
            println!("{key}");
            Ok(())
        }
        "stream" => {
            let fetch = required(args, "--fetch-uuid").map_err(bad)?;
            let base = env
                .get("WEBHOOKY_BASE_URL")
                .ok_or_else(|| bad("WEBHOOKY_BASE_URL is required".into()))?;
            let key = env
                .get("WEBHOOKY_API_KEY")
                .ok_or_else(|| bad("WEBHOOKY_API_KEY is required".into()))?;
            let secret = env
                .get("WEBHOOKY_API_SECRET")
                .ok_or_else(|| bad("WEBHOOKY_API_SECRET is required".into()))?;
            let config = Config::new(base.clone(), key.clone(), secret.clone());
            let mut options = StreamOptions {
                reconnect: !has(args, "--no-reconnect"),
                query_credentials: has(args, "--query-credentials"),
                ..Default::default()
            };
            if let Some(n) = value(args, "--max-records") {
                options.max_records = Some(
                    n.parse()
                        .map_err(|_| bad("invalid maximum record count".into()))?,
                );
            }
            let cancellation = CancellationToken::new();
            let signal = cancellation.clone();
            let signal_task = tokio::spawn(async move {
                if tokio::signal::ctrl_c().await.is_ok() {
                    signal.cancel();
                }
            });
            let result = noko_plugin_webhooky_stream::stream(
                &config,
                fetch,
                &options,
                cancellation,
                None,
                |record| {
                    if let Ok(line) = serde_json::to_string(&record) {
                        println!("{line}");
                    }
                },
                || {},
            )
            .await;
            signal_task.abort();
            result.map_err(|e| {
                if matches!(
                    &e,
                    noko_plugin_webhooky_core::WebhookyError::InvalidConfig(message)
                        if message == "invalid base URL"
                ) {
                    return (2, "VALIDATION_ERROR: invalid Webhooky base URL".into());
                }
                let code = if matches!(e, noko_plugin_webhooky_core::WebhookyError::Redaction(_)) {
                    2
                } else if e.is_terminal() {
                    4
                } else if matches!(
                    e,
                    noko_plugin_webhooky_core::WebhookyError::InvalidConfig(_)
                ) {
                    2
                } else {
                    5
                };
                (code, e.to_string())
            })
        }
        "verify" => {
            let workflow = env.contains_key("NOKO_PLUGIN_ID");
            let no_replay = has(args, "--no-replay-check");
            if workflow && no_replay {
                return Err(bad("replay checks are mandatory in workflow mode".into()));
            }
            let source = required(args, "--source-id").map_err(bad)?;
            let profile = match required(args, "--profile").map_err(bad)? {
                "svix-v1" => SignatureProfile::SvixV1,
                "timestamp-body-v1" => SignatureProfile::TimestampBodyV1,
                _ => return Err(bad("invalid signature profile".into())),
            };
            let timestamp = required(args, "--timestamp")
                .map_err(bad)?
                .parse()
                .map_err(|_| bad("invalid timestamp".into()))?;
            let signature = STANDARD
                .decode(required(args, "--signature").map_err(bad)?)
                .map_err(|_| bad("invalid signature encoding".into()))?;
            let secret = env
                .get("WEBHOOKY_VERIFY_SECRET")
                .ok_or_else(|| bad("WEBHOOKY_VERIFY_SECRET is required".into()))?;
            let mut body = Vec::new();
            io::stdin()
                .take(8 * 1024 * 1024 + 1)
                .read_to_end(&mut body)
                .map_err(|_| (5, "failed to read body".into()))?;
            if body.len() > 8 * 1024 * 1024 {
                return Err(bad("body too large".into()));
            }
            let now = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_err(|_| (5, "system clock unavailable".into()))?
                .as_secs() as i64;
            let signatures = [("v1", signature.as_slice())];
            let input = VerifyInput {
                profile,
                secret: secret.as_bytes(),
                message: SignedMessage {
                    delivery_id: value(args, "--delivery-id"),
                    timestamp,
                    body: &body,
                },
                signatures: &signatures,
                now,
                max_skew_secs: 300,
            };
            let result = if no_replay {
                verify_signature(&input)
            } else {
                let path = if workflow {
                    PathBuf::from(
                        env.get("NOKO_PLUGIN_STATE_DIR")
                            .ok_or_else(|| bad("NOKO_PLUGIN_STATE_DIR is required".into()))?,
                    )
                    .join("replay.sqlite3")
                } else {
                    PathBuf::from(required(args, "--replay-store").map_err(bad)?)
                };
                verify_and_record(&input, source, &path, 600, 100_000)
            };
            result.map_err(|e| (e.exit_code(), e.to_string()))?;
            println!("{{\"verified\":true}}");
            Ok(())
        }
        _ => Err(bad("unknown command".into())),
    }
}

fn cli_dedupe_key(source: &str, t: i64, payload: &str) -> Result<String, serde_json::Error> {
    let raw: Box<serde_json::value::RawValue> = serde_json::from_str(payload)?;
    Ok(noko_plugin_webhooky_core::dedupe_key(
        source,
        t,
        &noko_plugin_webhooky_core::canonical_json(&raw),
    ))
}

#[cfg(test)]
mod canonical_tests {
    use super::*;
    #[test]
    fn cli_key_matches_relay_for_large_numbers_and_reordered_fields() {
        let payload = r#"{ "z": 123456789012345678901234567890, "a": [2,1] }"#;
        let record: noko_plugin_webhooky_core::Record = serde_json::from_str(
            r#"{"t":9,"fetched":false,"payload":{"a":[2,1],"z":123456789012345678901234567890}}"#,
        )
        .unwrap();
        let key = cli_dedupe_key("s", 9, payload).unwrap();
        assert_eq!(
            noko_plugin_webhooky_core::ingest_relay_record("s", &record, false),
            noko_plugin_webhooky_core::RelayIngestResult::Accepted(key)
        );
        assert!(cli_dedupe_key("s", 9, "{").is_err());
    }
}
