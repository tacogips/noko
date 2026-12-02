//! One-shot probes against the persisted local listener.
use crate::composition::Composition;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

pub(super) async fn probe(ctx: &Composition, operation: &str) -> Result<(), String> {
    let file = ctx.home.join(".noko/serve-web.json");
    let value: serde_json::Value =
        serde_json::from_slice(&std::fs::read(file).map_err(|e| e.to_string())?)
            .map_err(|e| e.to_string())?;
    let host = value
        .get("host")
        .and_then(|v| v.as_str())
        .ok_or("invalid server address")?;
    let port = value
        .get("port")
        .and_then(|v| v.as_u64())
        .and_then(|p| u16::try_from(p).ok())
        .ok_or("invalid server port")?;
    let mut stream = tokio::net::TcpStream::connect((host, port))
        .await
        .map_err(|e| e.to_string())?;
    let request = match operation {
        "status" | "health" => {
            format!("GET /healthz HTTP/1.1\r\nHost: {host}:{port}\r\nConnection: close\r\n\r\n")
        }
        "overview" => {
            format!("GET /overview HTTP/1.1\r\nHost: {host}:{port}\r\nConnection: close\r\n\r\n")
        }
        "graphql" => {
            let body = r#"{"query":"{ __typename }"}"#;
            format!(
                "POST /graphql HTTP/1.1\r\nHost: {host}:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            )
        }
        _ => return Err("invalid probe".into()),
    };
    stream
        .write_all(request.as_bytes())
        .await
        .map_err(|e| e.to_string())?;
    let mut response = Vec::new();
    stream
        .read_to_end(&mut response)
        .await
        .map_err(|e| e.to_string())?;
    let response = String::from_utf8(response).map_err(|e| e.to_string())?;
    let (headers, body) = response
        .split_once("\r\n\r\n")
        .ok_or("invalid HTTP response")?;
    if !headers
        .lines()
        .next()
        .is_some_and(|s| s.starts_with("HTTP/1.1 2") || s.starts_with("HTTP/1.0 2"))
    {
        return Err(headers
            .lines()
            .next()
            .unwrap_or("invalid HTTP response")
            .into());
    }
    println!("{body}");
    Ok(())
}
