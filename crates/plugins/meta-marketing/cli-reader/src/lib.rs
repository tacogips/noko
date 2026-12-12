#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use noko_plugin_meta_core::{ApiVersion, GraphPath, GraphQuery};
use noko_tool_kit::{EnvMap, RunResult, Runner};
use std::{collections::BTreeMap, future::Future, pin::Pin};
use tokio::io::AsyncRead;
use tokio_util::sync::CancellationToken;

/// A stateless CLI runner using the environment supplied to each invocation.
#[derive(Default)]
pub struct Cli;
fn error(code: i32, message: &str) -> RunResult {
    RunResult {
        stdout: Vec::new(),
        stderr: format!("{message}\n").into_bytes(),
        exit_code: code,
    }
}
fn output(mut value: serde_json::Value) -> RunResult {
    value.sort_all_objects();
    RunResult {
        stdout: format!("{value}\n").into_bytes(),
        stderr: Vec::new(),
        exit_code: 0,
    }
}
fn ads_path(args: &[String]) -> Result<(&'static str, String), &'static str> {
    let (resource, action) = (
        args.get(1).map(String::as_str),
        args.get(2).map(String::as_str),
    );
    let operation = match (resource, action) {
        (Some("ad-accounts"), Some("list")) => ("meta.ads.ad-accounts.list", "me/adaccounts"),
        (Some("ad-accounts"), Some("get")) => ("meta.ads.ad-accounts.get", "act_{id}"),
        (Some("campaigns"), Some("list")) => ("meta.ads.campaigns.list", "act_{id}/campaigns"),
        (Some("campaigns"), Some("get")) => ("meta.ads.campaigns.get", "{id}"),
        (Some("ad-sets"), Some("list")) => ("meta.ads.ad-sets.list", "act_{id}/adsets"),
        (Some("ad-sets"), Some("get")) => ("meta.ads.ad-sets.get", "{id}"),
        (Some("ads"), Some("list")) => ("meta.ads.ads.list", "act_{id}/ads"),
        (Some("ads"), Some("get")) => ("meta.ads.ads.get", "{id}"),
        (Some("ad-creatives"), Some("list")) => {
            ("meta.ads.ad-creatives.list", "act_{id}/adcreatives")
        }
        (Some("ad-creatives"), Some("get")) => ("meta.ads.ad-creatives.get", "{id}"),
        (Some("insights"), Some("read")) => ("meta.ads.insights.read", "{id}/insights"),
        _ => return Err("invalid operation"),
    };
    let resolved = if operation.1.contains("{id}") {
        let id = args
            .get(4)
            .filter(|_| args.get(3).is_some_and(|flag| flag == "--id"))
            .ok_or("missing id")?;
        if args.len() != 5 || id.is_empty() || !id.bytes().all(|byte| byte.is_ascii_digit()) {
            return Err("invalid id");
        }
        operation.1.replace("{id}", id)
    } else {
        if args.len() != 3 {
            return Err("invalid arguments");
        }
        operation.1.to_owned()
    };
    GraphPath::parse(&resolved)?;
    Ok((operation.0, resolved))
}

impl Runner for Cli {
    fn run<'a>(
        &'a self,
        cancel: CancellationToken,
        args: &'a [String],
        env: &'a EnvMap,
        _stdin: Option<&'a mut (dyn AsyncRead + Unpin + Send)>,
    ) -> Pin<Box<dyn Future<Output = RunResult> + Send + 'a>> {
        Box::pin(async move {
            if args == ["catalog", "list"] {
                return output(
                    serde_json::json!({"ok":true,"surface":"reader","operations":noko_plugin_meta_catalog::reader_ops()}),
                );
            }
            if args == ["--help"] {
                return output(
                    serde_json::json!({"ok":true,"usage":"graph get --api-version VERSION --path PATH "}),
                );
            }
            if args == ["--version"] {
                return output(serde_json::json!({"ok":true,"version":env!("CARGO_PKG_VERSION")}));
            }
            let mut translated = Vec::new();
            let mut operation = "meta.graph.get";
            let args = if args.first().is_some_and(|value| value == "ads") {
                let (selected, path) = match ads_path(args) {
                    Ok(value) => value,
                    Err(message) => return error(2, message),
                };
                operation = selected;
                translated.extend([
                    "graph".to_owned(),
                    "get".to_owned(),
                    "--api-version".to_owned(),
                    "v25.0".to_owned(),
                    "--path".to_owned(),
                    path,
                ]);
                translated.as_slice()
            } else {
                args
            };
            if args.len() < 2
                || args[0] != "graph"
                || !["get", "collect"].contains(&args[1].as_str())
            {
                return error(2, "invalid command");
            }
            let collecting = args[1] == "collect";
            let mut flags = BTreeMap::new();
            let (pairs, remainder) = args[2..].as_chunks::<2>();
            for pair in pairs {
                if ![
                    "--api-version",
                    "--path",
                    "--query",
                    "--max-pages",
                    "--max-items",
                    "--max-bytes",
                ]
                .contains(&pair[0].as_str())
                    || pair[1].starts_with("--")
                    || flags.insert(pair[0].as_str(), pair[1].clone()).is_some()
                {
                    return error(2, "invalid arguments");
                }
            }
            if !remainder.is_empty() {
                return error(2, "invalid arguments");
            }
            let Some(version) = flags
                .get("--api-version")
                .and_then(|s| ApiVersion::parse(s).ok())
            else {
                return error(2, "invalid API version");
            };
            let Some(path) = flags.get("--path").and_then(|s| GraphPath::parse(s).ok()) else {
                return error(2, "invalid path");
            };

            let query = match GraphQuery::parse(flags.get("--query").map_or("", String::as_str)) {
                Ok(query) => query,
                Err(_) => return error(2, "invalid query"),
            };
            let limits = if collecting {
                let parse = |name: &str, max: usize| {
                    flags
                        .get(name)
                        .and_then(|s| s.parse::<usize>().ok())
                        .filter(|n| *n > 0 && *n <= max)
                };
                match (
                    parse("--max-pages", 1000),
                    parse("--max-items", 1_000_000),
                    parse("--max-bytes", 67_108_864),
                ) {
                    (Some(pages), Some(items), Some(bytes)) => Some(
                        noko_plugin_meta_read::CollectionBudget::new(pages, items, bytes),
                    ),
                    _ => return error(2, "invalid collection limits"),
                }
            } else {
                if ["--max-pages", "--max-items", "--max-bytes"]
                    .iter()
                    .any(|name| flags.contains_key(name))
                {
                    return error(2, "invalid arguments");
                }
                None
            };
            let Some(token) = env.get("META_ACCESS_TOKEN").filter(|s| !s.is_empty()) else {
                return error(3, "missing credential");
            };
            if let Some(budget) = limits {
                return match noko_plugin_meta_read::collect(
                    &version, &path, &query, token, &cancel, budget,
                )
                .await
                {
                    Ok(result) => match noko_plugin_meta_core::sanitize_json(
                        &serde_json::Value::Array(result.items),
                        token,
                    ) {
                        Ok(items) => output(
                            serde_json::json!({"ok":true,"operation":"meta.graph.collect","apiVersion":version.as_str(),"pages":result.pages,"bytes":result.bytes,"items":items}),
                        ),
                        Err(_) => error(2, "response redaction failed"),
                    },
                    Err(_) => error(4, "collection failed"),
                };
            }
            #[cfg(feature = "mock-provider")]
            let response = if let Some(origin) = env.get("NOKO_META_MOCK_ORIGIN") {
                noko_plugin_meta_read::transport::get_mock(
                    origin, &version, &path, &query, token, &cancel,
                )
                .await
            } else {
                noko_plugin_meta_read::transport::get_with_query(
                    &version, &path, &query, token, &cancel,
                )
                .await
            };
            #[cfg(not(feature = "mock-provider"))]
            let response = noko_plugin_meta_read::transport::get_with_query(
                &version, &path, &query, token, &cancel,
            )
            .await;
            match response {
                Ok((status, body)) if status.is_success() => {
                    match serde_json::from_slice::<serde_json::Value>(&body) {
                        Ok(provider) => {
                            match noko_plugin_meta_core::sanitize_json(&provider, token) {
                                Ok(provider) => output(
                                    serde_json::json!({"ok":true,"operation":operation,"apiVersion":version.as_str(),"status":status.as_u16(),"provider":provider}),
                                ),
                                Err(_) => error(2, "response redaction failed"),
                            }
                        }
                        Err(_) => error(4, "invalid response"),
                    }
                }
                Ok(_) => error(4, "provider failure"),
                #[cfg(feature = "mock-provider")]
                Err("invalid mock origin") => error(2, "invalid mock origin"),
                Err(_) => error(5, "transport failure"),
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn output_keys_are_sorted() {
        let result = output(serde_json::json!({"ok": true, "a": {"y": 2, "b": 3}}));
        assert_eq!(result.stdout, b"{\"a\":{\"b\":3,\"y\":2},\"ok\":true}\n");
    }
    #[tokio::test]
    async fn collection_limits_are_validated_before_credentials() {
        let cli = Cli;
        let env = EnvMap::default();
        let invalid = [
            "graph",
            "collect",
            "--api-version",
            "v25.0",
            "--path",
            "123",
            "--max-pages",
            "0",
            "--max-items",
            "5",
            "--max-bytes",
            "1000",
        ]
        .map(String::from);
        let result = cli
            .run(CancellationToken::new(), &invalid, &env, None)
            .await;
        assert_eq!(result.exit_code, 2);
        let valid = [
            "graph",
            "collect",
            "--api-version",
            "v25.0",
            "--path",
            "123",
            "--max-pages",
            "1",
            "--max-items",
            "5",
            "--max-bytes",
            "1000",
        ]
        .map(String::from);
        let result = cli.run(CancellationToken::new(), &valid, &env, None).await;
        assert_eq!(result.exit_code, 3);
    }
    #[test]
    fn ads_commands_are_restricted_to_reviewed_operations_and_numeric_ids() {
        let args = ["ads", "campaigns", "list", "--id", "123"].map(String::from);
        assert_eq!(
            ads_path(&args).expect("path"),
            ("meta.ads.campaigns.list", "act_123/campaigns".into())
        );
        let invalid = ["ads", "campaigns", "list", "--id", "../123"].map(String::from);
        assert!(ads_path(&invalid).is_err());
        let unsupported = ["ads", "tokens", "list"].map(String::from);
        assert!(ads_path(&unsupported).is_err());
        let accounts = ["ads", "ad-accounts", "list"].map(String::from);
        assert_eq!(ads_path(&accounts).expect("path").1, "me/adaccounts");
    }
}
