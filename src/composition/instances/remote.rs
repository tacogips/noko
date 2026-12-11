//! Authenticated remote operator transport.
use noko_httpx::{
    ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, bytes::Bytes, http, read_body,
};
use serde_json::{Value, json};
use std::{path::Path, time::Duration};
use tokio_util::sync::CancellationToken;
use url::Url;

fn operation_timeout(op: &str, args: &Value) -> Option<Duration> {
    let waits = match op {
        "instance.run" | "instance.cancel" => args.get("wait").and_then(Value::as_bool),
        "instance.reload" => args.get("waitIdle").and_then(Value::as_bool),
        _ => None,
    }
    .unwrap_or(false);
    if waits {
        args.get("timeoutSeconds")
            .and_then(Value::as_u64)
            .map(|seconds| Duration::from_secs(seconds.saturating_add(30)))
    } else {
        Some(Duration::from_secs(30))
    }
}

pub(crate) fn endpoint(raw: &str) -> Result<Url, String> {
    let url = Url::parse(raw).map_err(|_| "invalid server URL")?;
    let authority = raw
        .split_once("://")
        .map(|(_, rest)| rest.split(['/', '?', '#']).next().unwrap_or_default())
        .unwrap_or_default();
    let raw_path = raw
        .split_once("://")
        .and_then(|(_, rest)| rest.find('/').map(|index| &rest[index..]));
    let host = url.host_str().unwrap_or_default().trim_matches(['[', ']']);
    let loopback = host.eq_ignore_ascii_case("localhost") || matches!(host, "127.0.0.1" | "::1");
    if !matches!(url.scheme(), "http" | "https")
        || host.is_empty()
        || authority.contains('@')
        || url.query().is_some()
        || url.fragment().is_some()
        || url.path() != "/"
        || raw_path.is_some_and(|path| path != "/")
        || (url.scheme() == "http" && !loopback)
    {
        return Err("invalid server URL".into());
    }
    Ok(url)
}

async fn fetch(
    client: &HttpxClient,
    url: &Url,
    method: &str,
    token: &str,
    profile: &str,
    body: Vec<u8>,
    cancel: &CancellationToken,
) -> Result<Value, String> {
    let req = http::Request::builder()
        .method(method)
        .uri(url.as_str())
        .header("authorization", format!("Bearer {token}"))
        .header("x-noko-profile", profile)
        .header("content-type", "application/json")
        .body(Bytes::from(body))
        .map_err(|_| "invalid request")?;
    let response = client
        .execute(req, cancel)
        .await
        .map_err(|_| "server request failed")?;
    let status = response.status();
    let bytes = read_body(response, 8 * 1024 * 1024)
        .await
        .map_err(|_| "invalid server response")?;
    if !status.is_success() {
        return Err(format!("server returned HTTP {status}"));
    }
    serde_json::from_slice(&bytes).map_err(|_| "invalid server response".into())
}

pub(crate) async fn request(
    server: &str,
    token_file: Option<&Path>,
    profile: &str,
    op: &str,
    args: &Value,
    cancel: &CancellationToken,
) -> Result<Value, String> {
    let base = endpoint(server)?;
    let token_file = token_file.ok_or("--auth-token-file is required")?;
    let token = std::fs::read_to_string(token_file).map_err(|_| "cannot read auth token file")?;
    let token = token.trim();
    if token.is_empty() || token.contains(['\r', '\n']) {
        return Err("invalid auth token".into());
    }
    let client = HttpxClient::new(ClientOptions {
        timeout: Some(Duration::from_secs(30)),
        redirect: RedirectPolicy::RefuseRedirects,
        ..Default::default()
    });
    let bootstrap = fetch(
        &client,
        &base
            .join("/api/v1/bootstrap")
            .map_err(|_| "invalid server URL")?,
        "GET",
        token,
        profile,
        vec![],
        cancel,
    )
    .await?;
    if bootstrap.get("profile").and_then(Value::as_str) != Some(profile) {
        return Err("profile_conflict".into());
    }
    let (kind, field) = match op {
        "instance.reload" => ("mutation", "instanceReload"),
        "instance.run" => ("mutation", "instanceRun"),
        "instance.executions" => ("query", "instanceExecutions"),
        "instance.cancel" => ("mutation", "instanceCancel"),
        "environment.status" => ("query", "environmentStatus"),
        "environment.reload" => ("mutation", "environmentReload"),
        _ => return Err("operation is unavailable remotely".into()),
    };
    let mut body = json!({"query": format!("{kind}($input: JSON!) {{ {field}(input: $input) }}"), "variables": {"input": args}});
    body.sort_all_objects();
    let body = body.to_string().into_bytes();
    let client = HttpxClient::new(ClientOptions {
        timeout: operation_timeout(op, args),
        redirect: RedirectPolicy::RefuseRedirects,
        ..Default::default()
    });
    let response = fetch(
        &client,
        &base.join("/graphql").map_err(|_| "invalid server URL")?,
        "POST",
        token,
        profile,
        body,
        cancel,
    )
    .await?;
    if let Some(error) = response
        .get("errors")
        .and_then(Value::as_array)
        .and_then(|e| e.first())
    {
        return Err(error
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("operator request failed")
            .to_owned());
    }
    response
        .get("data")
        .and_then(|d| d.get(field))
        .cloned()
        .ok_or_else(|| "invalid operator response".into())
}

#[cfg(test)]
mod tests {
    use super::{endpoint, operation_timeout};
    use serde_json::json;
    use std::time::Duration;

    #[test]
    fn remote_wait_timeout_matches_server_wait() {
        for (op, flag) in [
            ("instance.run", "wait"),
            ("instance.cancel", "wait"),
            ("instance.reload", "waitIdle"),
        ] {
            assert_eq!(operation_timeout(op, &json!({(flag): true})), None);
            assert_eq!(
                operation_timeout(op, &json!({(flag): true, "timeoutSeconds": 120})),
                Some(Duration::from_secs(150))
            );
            assert_eq!(
                operation_timeout(op, &json!({(flag): false, "timeoutSeconds": 120})),
                Some(Duration::from_secs(30))
            );
        }
        assert_eq!(
            operation_timeout("instance.executions", &json!({"wait": true})),
            Some(Duration::from_secs(30))
        );
    }

    #[test]
    fn validates_endpoints() {
        for valid in [
            "http://localhost:3000",
            "http://127.0.0.1",
            "http://[::1]",
            "https://example.test/",
        ] {
            assert!(endpoint(valid).is_ok(), "{valid}");
        }
        for invalid in [
            "http://example.test",
            "ftp://localhost",
            "http://user@localhost",
            "http://localhost/a",
            "http://localhost/a/..",
            "http://localhost/?a",
            "http://localhost/#a",
        ] {
            assert!(endpoint(invalid).is_err(), "{invalid}");
        }
    }
}
