#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use noko_plugin_meta_core::{ApiVersion, GraphPath};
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
fn typed_delete(args: &[String]) -> Result<(&'static str, &str), &'static str> {
    let operation = match (
        args.get(1).map(String::as_str),
        args.get(2).map(String::as_str),
    ) {
        (Some("campaigns"), Some("delete")) => "meta.ads.campaign.delete",
        (Some("ad-sets"), Some("delete")) => "meta.ads.adset.delete",
        (Some("ads"), Some("delete")) => "meta.ads.ad.delete",
        (Some("ad-creatives"), Some("delete")) => "meta.ads.adcreative.delete",
        _ => return Err("invalid operation"),
    };
    if args.len() != 7
        || args[3] != "--id"
        || args[5] != "--confirm-id"
        || args[4] != args[6]
        || args[4].is_empty()
        || !args[4].bytes().all(|b| b.is_ascii_digit())
    {
        return Err("invalid id or confirmation");
    }
    GraphPath::parse(&args[4])?;
    Ok((operation, &args[4]))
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
                    serde_json::json!({"ok":true,"surface":"deleter","operations":noko_plugin_meta_catalog::deleter_ops()}),
                );
            }
            if args == ["--help"] {
                return output(
                    serde_json::json!({"ok":true,"usage":"graph delete --api-version VERSION --path PATH --confirm-path PATH"}),
                );
            }
            if args == ["--version"] {
                return output(serde_json::json!({"ok":true,"version":env!("CARGO_PKG_VERSION")}));
            }
            let mut translated = Vec::new();
            let mut operation = "meta.generic.delete";
            let args = if args.first().is_some_and(|arg| arg == "ads") {
                let (selected, id) = match typed_delete(args) {
                    Ok(value) => value,
                    Err(message) => return error(2, message),
                };
                operation = selected;
                translated.extend([
                    "graph".to_owned(),
                    "delete".to_owned(),
                    "--api-version".to_owned(),
                    "v25.0".to_owned(),
                    "--path".to_owned(),
                    id.to_owned(),
                    "--confirm-path".to_owned(),
                    id.to_owned(),
                ]);
                translated.as_slice()
            } else {
                args
            };
            if args.len() < 2 || args[0] != "graph" || args[1] != "delete" {
                return error(2, "invalid command");
            }
            let mut flags = BTreeMap::new();
            let (pairs, remainder) = args[2..].as_chunks::<2>();
            for pair in pairs {
                if !["--api-version", "--path", "--confirm-path"].contains(&pair[0].as_str())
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
            if flags.get("--confirm-path").map(String::as_str) != Some(path.as_str()) {
                return error(2, "confirmation does not match path");
            }
            let Some(token) = env.get("META_ACCESS_TOKEN").filter(|s| !s.is_empty()) else {
                return error(3, "missing credential");
            };
            match noko_plugin_meta_deleter::delete_with_cancel(&version, &path, token, &cancel)
                .await
            {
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
    async fn typed_confirmation_is_checked_before_credentials() {
        let env = EnvMap::default();
        let bad = [
            "ads",
            "campaigns",
            "delete",
            "--id",
            "123",
            "--confirm-id",
            "124",
        ]
        .map(String::from);
        assert_eq!(
            Cli.run(CancellationToken::new(), &bad, &env, None)
                .await
                .exit_code,
            2
        );
        let good = [
            "ads",
            "campaigns",
            "delete",
            "--id",
            "123",
            "--confirm-id",
            "123",
        ]
        .map(String::from);
        assert_eq!(
            Cli.run(CancellationToken::new(), &good, &env, None)
                .await
                .exit_code,
            3
        );
    }

    #[test]
    fn typed_delete_requires_matching_numeric_confirmation() {
        for resource in ["campaigns", "ad-sets", "ads", "ad-creatives"] {
            let args = [
                "ads",
                resource,
                "delete",
                "--id",
                "123",
                "--confirm-id",
                "123",
            ]
            .map(String::from);
            assert!(typed_delete(&args).is_ok());
            let mismatch = [
                "ads",
                resource,
                "delete",
                "--id",
                "123",
                "--confirm-id",
                "124",
            ]
            .map(String::from);
            assert!(typed_delete(&mismatch).is_err());
        }
        let invalid = [
            "ads",
            "ads",
            "delete",
            "--id",
            "../1",
            "--confirm-id",
            "../1",
        ]
        .map(String::from);
        assert!(typed_delete(&invalid).is_err());
    }
}
