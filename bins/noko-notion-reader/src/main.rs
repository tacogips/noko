#![forbid(unsafe_code)]
use noko_plugin_notion_cli::serde_json::{self, Value, json};
use noko_plugin_notion_core::{
    DEFAULT_MAX_BODY_BYTES, NotionRole,
    transport::{Transport, notion_request},
};
use tokio_util::sync::CancellationToken;

#[cfg(test)]
#[path = "../../../crates/plugins/notion/read/src/resolvers.rs"]
mod test_resolvers;
#[cfg(not(test))]
use noko_plugin_notion_read::resolvers;
#[cfg(test)]
use test_resolvers as resolvers;

#[derive(Default)]
struct Destinations {
    #[cfg(test)]
    loopback: Option<String>,
}

async fn read_direct(
    name: &str,
    args: &serde_json::Map<String, Value>,
    token: &str,
    destination: &Destinations,
) -> Result<Value, String> {
    let plan = noko_plugin_notion_read::build_request(name, args).map_err(|e| e.to_string())?;
    let request = notion_request(plan.method, &plan.path, plan.body.as_ref(), token)
        .map_err(|e| e.to_string())?;
    #[cfg(test)]
    let request = if let Some(origin) = &destination.loopback {
        let target = url::Url::parse(origin).expect("loopback origin");
        assert_eq!(target.scheme(), "http");
        assert_eq!(target.host_str(), Some("127.0.0.1"));
        assert_eq!(target.path(), "/");
        assert!(target.query().is_none() && target.fragment().is_none());
        let path = request
            .uri()
            .path_and_query()
            .expect("request path")
            .as_str()
            .to_owned();
        let (mut parts, body) = request.into_parts();
        parts.uri = format!("{}{}", origin.trim_end_matches('/'), path)
            .parse()
            .unwrap();
        http::Request::from_parts(parts, body)
    } else {
        request
    };
    #[cfg(not(test))]
    let _ = destination;
    #[cfg(test)]
    let transport = if destination.loopback.is_some() {
        Transport::loopback_fixture()
    } else {
        Transport::new()
    };
    #[cfg(not(test))]
    let transport = Transport::new();
    let response = transport
        .execute(request, &CancellationToken::new(), DEFAULT_MAX_BODY_BYTES)
        .await
        .map_err(|_| "provider request failed".to_owned())?;
    if !response.status.is_success() {
        return Err(format!("provider status {}", response.status));
    }
    serde_json::from_slice(&response.body).map_err(|_| "invalid provider response".to_owned())
}

async fn read_operation(
    name: &str,
    args: &serde_json::Map<String, Value>,
    token: &str,
) -> Result<Value, String> {
    read_operation_with(name, args, token, &Destinations::default()).await
}

async fn read_operation_with(
    name: &str,
    args: &serde_json::Map<String, Value>,
    token: &str,
    destination: &Destinations,
) -> Result<Value, String> {
    if name == "findChildPage" {
        let parent = args
            .get("parentId")
            .and_then(Value::as_str)
            .ok_or("missing parentId")?;
        let title = args
            .get("title")
            .and_then(Value::as_str)
            .ok_or("missing title")?;
        return resolvers::find_child_page(parent, title, |id, cursor| {
            let token = token.to_owned();
            async move {
                let mut params = serde_json::Map::new();
                params.insert("id".into(), json!(id));
                params.insert("pageSize".into(), json!(100));
                if let Some(cursor) = cursor {
                    params.insert("startCursor".into(), json!(cursor));
                }
                read_direct("blockChildren", &params, &token, destination)
                    .await
                    .map_err(resolvers::ResolveError::Page)
            }
        })
        .await
        .map_err(|e| e.to_string());
    }
    if matches!(name, "downloadBlockImage" | "downloadBlockFile") {
        let id = args.get("id").and_then(Value::as_str).ok_or("missing id")?;
        let block = read_direct("block", args, token, destination).await?;
        #[cfg(test)]
        if let Some(origin) = &destination.loopback {
            return resolvers::download_block_loopback(
                &block,
                id,
                name == "downloadBlockImage",
                &CancellationToken::new(),
                origin,
            )
            .await
            .map_err(|e| e.to_string());
        }
        return resolvers::download_block(
            &block,
            id,
            name == "downloadBlockImage",
            &CancellationToken::new(),
        )
        .await
        .map_err(|e| e.to_string());
    }
    read_direct(name, args, token, destination).await
}

async fn request(name: String, args: Value, token: String) -> Value {
    let Some(map) = args.as_object() else {
        return json!({"data":null,"errors":[{"message":"invalid arguments"}],"extensions":{}});
    };

    match read_operation(&name, map, &token).await {
        Ok(value) => json!({"data":{name:value},"errors":[],"extensions":{}}),
        Err(message) => json!({"data":null,"errors":[{"message":message}],"extensions":{}}),
    }
}

#[tokio::main]
async fn main() {
    let env: noko_tool_kit::EnvMap = std::env::vars().collect();
    let token = env.get("NOTION_API_KEY").cloned().unwrap_or_default();
    let args: Vec<String> = std::env::args().skip(1).collect();
    let code = noko_plugin_notion_cli::run(NotionRole::Reader, &args, &env, move |name, args| {
        request(name, args, token.clone())
    })
    .await;
    std::process::exit(code);
}

#[cfg(test)]
mod wire_tests;
