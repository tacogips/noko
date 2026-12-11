//! One-shot probes against the persisted local listener.
use crate::composition::Composition;
use noko_httpx::{
    ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, bytes::Bytes, http, read_body,
};
use std::{
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

pub(super) async fn probe(ctx: &Composition, operation: &str) -> Result<(), String> {
    let file = ctx.home.join(".noko/serve-web.json");
    let bytes = noko_fsafe::read_private(
        &file,
        16 * 1024,
        &noko_fsafe::OwnerCheck {
            want_dir: false,
            require_single_link: true,
            allowed_perm: Some(0o600),
        },
    )
    .map_err(|e| e.to_string())?;
    let value: serde_json::Value = serde_json::from_slice(&bytes).map_err(|e| e.to_string())?;
    let bind: IpAddr = value
        .get("host")
        .and_then(|v| v.as_str())
        .ok_or("invalid server address")?
        .parse()
        .map_err(|_| "invalid server address")?;
    let port = value
        .get("port")
        .and_then(|v| v.as_u64())
        .and_then(|p| u16::try_from(p).ok())
        .filter(|p| *p != 0)
        .ok_or("invalid server port")?;
    let local = bind.is_loopback() || bind.is_unspecified();
    let dial = match bind {
        IpAddr::V4(ip) if ip.is_unspecified() => IpAddr::V4(Ipv4Addr::LOCALHOST),
        IpAddr::V6(ip) if ip.is_unspecified() => IpAddr::V6(Ipv6Addr::LOCALHOST),
        ip => ip,
    };
    let (method, path, body) = match operation {
        "status" | "health" => ("GET", "/healthz", ""),
        "overview" => ("GET", "/overview", ""),
        "graphql" if !local => {
            return Err("local GraphQL probing requires a loopback or wildcard listener".into());
        }
        "graphql" => ("POST", "/graphql", r#"{"query":"{ __typename }"}"#),
        _ => return Err("invalid probe".into()),
    };
    let mut request = http::Request::builder()
        .method(method)
        .uri(format!("http://{}{path}", SocketAddr::new(dial, port)));
    if operation == "graphql" {
        let token = value
            .get("probe_token")
            .and_then(|v| v.as_str())
            .filter(|v| !v.is_empty())
            .ok_or("local GraphQL probe token missing")?;
        request = request
            .header("authorization", format!("Bearer {token}"))
            .header("content-type", "application/json");
    }
    let request = request
        .body(Bytes::copy_from_slice(body.as_bytes()))
        .map_err(|e| e.to_string())?;
    let client = HttpxClient::new(ClientOptions {
        timeout: Some(Duration::from_secs(5)),
        redirect: RedirectPolicy::RefuseRedirects,
        ..Default::default()
    });
    let cancel = CancellationToken::new();
    let response = client
        .execute(request, &cancel)
        .await
        .map_err(|e| e.to_string())?;
    let status = response.status();
    let body = tokio::time::timeout(Duration::from_secs(5), read_body(response, 1024 * 1024))
        .await
        .map_err(|_| "probe response timed out")?
        .map_err(|e| e.to_string())?;
    if !status.is_success() {
        return Err(format!("HTTP {status}"));
    }
    println!("{}", String::from_utf8(body).map_err(|e| e.to_string())?);
    Ok(())
}
