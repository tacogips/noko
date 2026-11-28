#![forbid(unsafe_code)]
//! Loopback GraphQL endpoint shared by the tier-specific executables.
use std::{collections::HashMap, sync::Arc, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::Semaphore,
};

/// Enforce the selected tier before invoking an operation handler.
#[must_use]
pub fn dispatch<F>(
    role: noko_plugin_notion_core::NotionRole,
    name: &str,
    args: serde_json::Value,
    handler: F,
) -> serde_json::Value
where
    F: FnOnce(&str, serde_json::Value) -> serde_json::Value,
{
    let legacy = matches!(name, "publishPage" | "uploadLocalFile");
    if !(noko_plugin_notion_core::catalog::allowed(role, name)
        || (legacy && role.allows_mutation()))
    {
        return serde_json::json!({"data": null, "errors": [{"message": "CAPABILITY_DENIED"}], "extensions": {}});
    }
    handler(name, args)
}

const MAX_HEADERS: usize = 16 * 1024;
const MAX_BODY: usize = 500_000;

/// Parse an HTTP request head and enforce the local endpoint policy.
/// Returns the content length, or an HTTP rejection status.
pub fn validate_head(head: &[u8], token: Option<&str>) -> Result<usize, u16> {
    if head.len() > MAX_HEADERS {
        return Err(431);
    }
    let text = std::str::from_utf8(head).map_err(|_| 400_u16)?;
    let mut lines = text.split("\r\n");
    if lines.next() != Some("POST /graphql HTTP/1.1") {
        return Err(400);
    }
    let mut headers = HashMap::new();
    for line in lines {
        if line.is_empty() {
            continue;
        }
        let (name, value) = line.split_once(':').ok_or(400_u16)?;
        if name.is_empty() || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
            return Err(400);
        }
        if headers
            .insert(name.to_ascii_lowercase(), value.trim())
            .is_some()
        {
            return Err(400);
        }
    }
    if headers.contains_key("origin") {
        return Err(403);
    }
    if headers.contains_key("transfer-encoding") {
        return Err(400);
    }
    let host = headers.get("host").ok_or(400_u16)?;
    let (hostname, port) = host.rsplit_once(':').ok_or(400_u16)?;
    if !(hostname.eq_ignore_ascii_case("localhost") || hostname == "127.0.0.1")
        || port.parse::<u16>().is_err()
    {
        return Err(403);
    }
    if let Some(expected) = token
        && headers.get("authorization").copied() != Some(format!("Bearer {expected}").as_str())
    {
        return Err(401);
    }
    let size: usize = headers
        .get("content-length")
        .ok_or(400_u16)?
        .parse()
        .map_err(|_| 400_u16)?;
    if size > MAX_BODY {
        return Err(413);
    }
    Ok(size)
}

async fn respond(stream: &mut TcpStream, status: u16, body: &[u8]) -> std::io::Result<()> {
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        413 => "Payload Too Large",
        431 => "Request Header Fields Too Large",
        _ => "Internal Server Error",
    };
    let head = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes()).await?;
    stream.write_all(body).await
}

async fn connection<F, Fut>(
    mut stream: TcpStream,
    token: Option<String>,
    handler: Arc<F>,
) -> std::io::Result<()>
where
    F: Fn(serde_json::Value) -> Fut + Send + Sync + 'static,
    Fut: std::future::Future<Output = serde_json::Value> + Send,
{
    let mut bytes = Vec::new();
    let (end, size) = loop {
        let mut buf = [0; 4096];
        let n = stream.read(&mut buf).await?;
        if n == 0 {
            return Ok(());
        }
        bytes.extend_from_slice(&buf[..n]);
        if let Some(pos) = bytes.windows(4).position(|w| w == b"\r\n\r\n") {
            let end = pos + 4;
            match validate_head(&bytes[..end], token.as_deref()) {
                Ok(size) => break (end, size),
                Err(status) => return respond(&mut stream, status, b"{}").await,
            }
        }
        if bytes.len() > MAX_HEADERS {
            return respond(&mut stream, 431, b"{}").await;
        }
    };
    if bytes.len() - end > size {
        return respond(&mut stream, 400, b"{}").await;
    }
    while bytes.len() - end < size {
        let mut buf = [0; 4096];
        let remaining = size - (bytes.len() - end);
        let n = stream.read(&mut buf[..remaining.min(4096)]).await?;
        if n == 0 {
            return Ok(());
        }
        bytes.extend_from_slice(&buf[..n]);
    }
    let Ok(value) = serde_json::from_slice(&bytes[end..]) else {
        return respond(&mut stream, 400, b"{}").await;
    };
    let result = handler(value).await;
    let body = serde_json::to_vec(&result).unwrap_or_else(|_| b"{}".to_vec());
    respond(&mut stream, 200, &body).await
}

/// Serve the supplied handler on IPv4 loopback, with bounded concurrency and request time.
pub async fn serve<F, Fut>(port: u16, token: Option<String>, handler: F) -> std::io::Result<()>
where
    F: Fn(serde_json::Value) -> Fut + Send + Sync + 'static,
    Fut: std::future::Future<Output = serde_json::Value> + Send,
{
    let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, port)).await?;
    let semaphore = Arc::new(Semaphore::new(16));
    let handler = Arc::new(handler);
    loop {
        let permit = Arc::clone(&semaphore)
            .acquire_owned()
            .await
            .map_err(std::io::Error::other)?;
        let (stream, _) = listener.accept().await?;
        let handler = Arc::clone(&handler);
        let token = token.clone();
        tokio::spawn(async move {
            let _permit = permit;
            let _ =
                tokio::time::timeout(Duration::from_secs(120), connection(stream, token, handler))
                    .await;
        });
    }
}

/// JSON types used by tier-specific adapters.
pub use serde_json;

/// Dispatch a named command only after tier authorization.
pub async fn execute<F, Fut>(
    role: noko_plugin_notion_core::NotionRole,
    name: String,
    args: serde_json::Value,
    handler: &F,
) -> serde_json::Value
where
    F: Fn(String, serde_json::Value) -> Fut,
    Fut: std::future::Future<Output = serde_json::Value>,
{
    let legacy = matches!(name.as_str(), "publishPage" | "uploadLocalFile");
    if !(noko_plugin_notion_core::catalog::allowed(role, &name)
        || (legacy && role.allows_mutation()))
    {
        return serde_json::json!({"data": null, "errors": [{"message": "CAPABILITY_DENIED"}], "extensions": {}});
    }
    handler(name, args).await
}

fn selection_start(query: &str) -> Option<usize> {
    let mut quoted = false;
    let mut escaped = false;
    let mut comment = false;
    let mut parens = 0_u32;
    for (index, c) in query.char_indices() {
        if comment {
            if c == '\n' {
                comment = false;
            }
            continue;
        }
        if quoted {
            if escaped {
                escaped = false;
            } else if c == '\\' {
                escaped = true;
            } else if c == '"' {
                quoted = false;
            }
            continue;
        }
        match c {
            '#' => comment = true,
            '"' => quoted = true,
            '(' => parens = parens.checked_add(1)?,
            ')' => parens = parens.checked_sub(1)?,
            '{' if parens == 0 => return Some(index + 1),
            _ => {}
        }
    }
    None
}

/// Parse a minimal named GraphQL operation and invoke the tier adapter.
pub async fn graphql<F, Fut>(
    role: noko_plugin_notion_core::NotionRole,
    request: serde_json::Value,
    handler: &F,
) -> serde_json::Value
where
    F: Fn(String, serde_json::Value) -> Fut,
    Fut: std::future::Future<Output = serde_json::Value>,
{
    let Some(query) = request.get("query").and_then(serde_json::Value::as_str) else {
        return serde_json::json!({"data": null, "errors": [{"message":"missing query"}], "extensions": {}});
    };
    let Some(selection) = selection_start(query).and_then(|index| query.get(index..)) else {
        return serde_json::json!({"data": null, "errors": [{"message":"invalid query"}], "extensions": {}});
    };
    let selection = selection.trim_start();
    let end = selection
        .find(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
        .unwrap_or(selection.len());
    let first = &selection[..end];
    let rest = selection[end..].trim_start();
    let (name, tail) = if let Some(rest) = rest.strip_prefix(':') {
        let rest = rest.trim_start();
        let end = rest
            .find(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
            .unwrap_or(rest.len());
        (&rest[..end], &rest[end..])
    } else {
        (first, rest)
    };
    if name.is_empty()
        || (noko_plugin_notion_core::catalog::operation(name).is_none()
            && !matches!(name, "publishPage" | "uploadLocalFile"))
    {
        return serde_json::json!({"data": null, "errors": [{"message":"unknown operation"}], "extensions": {}});
    }
    let mut args = serde_json::Map::new();
    if let Some(raw) = tail.trim_start().strip_prefix('(') {
        let Some((raw, _)) = raw.split_once(')') else {
            return serde_json::json!({"data":null,"errors":[{"message":"invalid arguments"}],"extensions":{}});
        };
        for part in raw.split(',').filter(|part| !part.trim().is_empty()) {
            let Some((key, value)) = part.split_once(':') else {
                return serde_json::json!({"data":null,"errors":[{"message":"invalid arguments"}],"extensions":{}});
            };
            let key = key.trim();
            if key.is_empty()
                || !key.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
                || args.contains_key(key)
            {
                return serde_json::json!({"data":null,"errors":[{"message":"invalid arguments"}],"extensions":{}});
            }
            let value = value.trim();
            let parsed = if let Some(variable) = value.strip_prefix('$') {
                request
                    .get("variables")
                    .and_then(|v| v.get(variable))
                    .cloned()
            } else {
                serde_json::from_str(value).ok()
            };
            let Some(parsed) = parsed else {
                return serde_json::json!({"data":null,"errors":[{"message":"invalid arguments"}],"extensions":{}});
            };
            args.insert(key.to_owned(), parsed);
        }
    }
    let args = serde_json::Value::Object(args);
    execute(role, name.to_owned(), args, handler).await
}

/// Dispatch a legacy workflow event before generic GraphQL handling.
pub async fn workflow<F, Fut>(
    role: noko_plugin_notion_core::NotionRole,
    event: serde_json::Value,
    handler: &F,
) -> serde_json::Value
where
    F: Fn(String, serde_json::Value) -> Fut,
    Fut: std::future::Future<Output = serde_json::Value>,
{
    if let Some(operation) = event
        .pointer("/config/operation")
        .and_then(serde_json::Value::as_str)
        && matches!(operation, "publishPage" | "uploadLocalFile")
    {
        return execute(role, operation.to_owned(), event.clone(), handler).await;
    }
    let Some(query) = event
        .pointer("/config/queryTemplate")
        .or_else(|| event.get("query"))
        .and_then(serde_json::Value::as_str)
    else {
        return serde_json::json!({"data":null,"errors":[{"message":"invalid workflow event"}],"extensions":{}});
    };
    let variables = event
        .pointer("/config/variablesTemplate")
        .or_else(|| event.get("arguments"))
        .cloned()
        .unwrap_or_else(|| serde_json::json!({}));
    if !variables.is_object() {
        return serde_json::json!({"data":null,"errors":[{"message":"invalid workflow variables"}],"extensions":{}});
    }
    graphql(
        role,
        serde_json::json!({"query":query,"variables":variables}),
        handler,
    )
    .await
}

/// Run a standalone command using a tier-specific async provider adapter.
pub async fn run<F, Fut>(
    role: noko_plugin_notion_core::NotionRole,
    args: &[String],
    env: &noko_tool_kit::EnvMap,
    handler: F,
) -> i32
where
    F: Fn(String, serde_json::Value) -> Fut + Send + Sync + Clone + 'static,
    Fut: std::future::Future<Output = serde_json::Value> + Send + 'static,
{
    if let Some(event) = env.get("NOKO_PLUGIN_EVENT_JSON") {
        let event = match serde_json::from_str(event) {
            Ok(event) => event,
            Err(_) => {
                eprintln!("invalid workflow event");
                return 2;
            }
        };
        let result = workflow(role, event, &handler).await;
        let failed = result
            .get("errors")
            .and_then(serde_json::Value::as_array)
            .is_some_and(|errors| !errors.is_empty());
        println!("{result}");
        return if failed { 2 } else { 0 };
    }
    let Some(command) = args.first().map(String::as_str) else {
        eprintln!("usage: notion <operation|graphql|serve> [JSON]");
        return 2;
    };
    if matches!(command, "--help" | "-h") {
        println!("Usage: notion <operation|graphql|serve> [JSON]");
        return 0;
    }
    if command == "--version" {
        println!("{}", env!("CARGO_PKG_VERSION"));
        return 0;
    }
    if command == "serve" {
        let port = if args.len() == 1 {
            8787
        } else if args.len() == 3 && args[1] == "--port" {
            match args[2].parse::<u16>() {
                Ok(p) => p,
                Err(_) => return 2,
            }
        } else {
            return 2;
        };
        let token = env.get("NOTION_GATEWAY_SERVER_TOKEN").cloned();
        return match serve(port, token, move |request| {
            let handler = handler.clone();
            async move { graphql(role, request, &handler).await }
        })
        .await
        {
            Ok(()) => 0,
            Err(error) => {
                eprintln!("server error: {error}");
                1
            }
        };
    }
    let input = match args.get(1) {
        Some(s) => match serde_json::from_str(s) {
            Ok(v) => v,
            Err(_) => {
                eprintln!("invalid JSON");
                return 2;
            }
        },
        None => serde_json::json!({}),
    };
    let result = if command == "graphql" {
        graphql(role, input, &handler).await
    } else {
        execute(role, command.to_owned(), input, &handler).await
    };
    let failed = result
        .get("errors")
        .and_then(serde_json::Value::as_array)
        .is_some_and(|errors| !errors.is_empty());
    if command == "graphql" {
        println!("{result}");
    } else {
        println!(
            "{}",
            serde_json::json!({"ok": !failed, "data": result.get("data"), "errors": result.get("errors")})
        );
    }
    if failed { 2 } else { 0 }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn loopback_http_enforces_origin_and_response_headers() {
        async fn exchange(request: &[u8]) -> String {
            let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 0))
                .await
                .unwrap();
            let addr = listener.local_addr().unwrap();
            let task = tokio::spawn(async move {
                let (stream, _) = listener.accept().await.unwrap();
                connection(
                    stream,
                    None,
                    Arc::new(|_: serde_json::Value| async { serde_json::json!({"data":{}}) }),
                )
                .await
                .unwrap();
            });
            let mut client = TcpStream::connect(addr).await.unwrap();
            client.write_all(request).await.unwrap();
            let mut reply = String::new();
            client.read_to_string(&mut reply).await.unwrap();
            task.await.unwrap();
            reply
        }
        let good = exchange(
            b"POST /graphql HTTP/1.1\r\nHost: localhost:8787\r\nContent-Length: 2\r\n\r\n{}",
        )
        .await;
        assert!(good.starts_with("HTTP/1.1 200"));
        assert!(good.contains("Connection: close\r\n"));
        assert!(good.contains("Cache-Control: no-store\r\n"));
        let denied = exchange(b"POST /graphql HTTP/1.1\r\nHost: localhost:8787\r\nOrigin: https://example.test\r\nContent-Length: 0\r\n\r\n").await;
        assert!(denied.starts_with("HTTP/1.1 403"));
    }
    #[tokio::test]
    async fn workflow_query_maps_variable_names_to_arguments() {
        let handler = |name: String, args: serde_json::Value| async move {
            serde_json::json!({"name":name,"args":args})
        };
        let event = serde_json::json!({"config":{"queryTemplate":"query($pageId: ID!) { page(id: $pageId) { id } }"},"arguments":{"pageId":"abc"}});
        let result = workflow(noko_plugin_notion_core::NotionRole::Reader, event, &handler).await;
        assert_eq!(result["name"], "page");
        assert_eq!(result["args"]["id"], "abc");
        assert!(result["args"].get("pageId").is_none());
    }
    #[tokio::test]
    async fn workflow_event_is_intercepted_and_reader_denied() {
        use std::sync::atomic::{AtomicBool, Ordering};
        let called = AtomicBool::new(false);
        let handler = |_: String, _: serde_json::Value| {
            called.store(true, Ordering::SeqCst);
            async { serde_json::json!({}) }
        };
        let event =
            serde_json::json!({"config":{"operation":"uploadLocalFile"},"arguments":{"path":"x"}});
        let result = workflow(noko_plugin_notion_core::NotionRole::Reader, event, &handler).await;
        assert_eq!(result["errors"][0]["message"], "CAPABILITY_DENIED");
        assert!(!called.load(Ordering::SeqCst));
    }
    #[tokio::test]
    async fn reader_denies_mutations_before_handler() {
        use std::sync::atomic::{AtomicBool, Ordering};
        let called = AtomicBool::new(false);
        let handler = |_: String, _: serde_json::Value| {
            called.store(true, Ordering::SeqCst);
            async { serde_json::json!({}) }
        };
        for name in ["createPage", "publishPage", "uploadLocalFile"] {
            let result = execute(
                noko_plugin_notion_core::NotionRole::Reader,
                name.into(),
                serde_json::json!({}),
                &handler,
            )
            .await;
            assert_eq!(result["errors"][0]["message"], "CAPABILITY_DENIED");
        }
        assert!(!called.load(Ordering::SeqCst));
    }
    #[test]
    fn rejects_unsafe_http_forms() {
        assert_eq!(
            validate_head(
                b"POST /graphql HTTP/1.1\r\nHost: localhost:8787\r\nContent-Length: 2\r\n\r\n",
                None
            ),
            Ok(2)
        );
        for (extra, status) in [
            ("Origin: https://example.test\r\n", 403),
            ("Transfer-Encoding: chunked\r\n", 400),
            ("Host: localhost:9\r\n", 400),
        ] {
            let h = format!(
                "POST /graphql HTTP/1.1\r\nHost: localhost:8787\r\nContent-Length: 2\r\n{extra}\r\n"
            );
            assert_eq!(validate_head(h.as_bytes(), None), Err(status));
        }
        assert_eq!(
            validate_head(
                b"POST /graphql HTTP/1.1\r\nHost: evil.test:8787\r\nContent-Length: 0\r\n\r\n",
                None
            ),
            Err(403)
        );
        assert_eq!(
            validate_head(
                b"POST /graphql HTTP/1.1\r\nHost: localhost:8787\r\nContent-Length: 0\r\n\r\n",
                Some("secret")
            ),
            Err(401)
        );
    }
}
