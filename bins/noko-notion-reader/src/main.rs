#![forbid(unsafe_code)]
use noko_plugin_notion_cli::serde_json::{self, Value, json};
use noko_plugin_notion_core::{
    DEFAULT_MAX_BODY_BYTES, NotionRole,
    transport::{Transport, notion_request},
};
use tokio_util::sync::CancellationToken;

async fn read_direct(
    name: &str,
    args: &serde_json::Map<String, Value>,
    token: &str,
) -> Result<Value, String> {
    let plan = noko_plugin_notion_read::build_request(name, args).map_err(|e| e.to_string())?;
    let request = notion_request(plan.method, &plan.path, plan.body.as_ref(), token)
        .map_err(|e| e.to_string())?;
    let response = Transport::new()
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
    if name == "findChildPage" {
        let parent = args
            .get("parentId")
            .and_then(Value::as_str)
            .ok_or("missing parentId")?;
        let title = args
            .get("title")
            .and_then(Value::as_str)
            .ok_or("missing title")?;
        return noko_plugin_notion_read::resolvers::find_child_page(parent, title, |id, cursor| {
            let token = token.to_owned();
            async move {
                let mut params = serde_json::Map::new();
                params.insert("id".into(), json!(id));
                params.insert("pageSize".into(), json!(100));
                if let Some(cursor) = cursor {
                    params.insert("startCursor".into(), json!(cursor));
                }
                read_direct("blockChildren", &params, &token)
                    .await
                    .map_err(noko_plugin_notion_read::resolvers::ResolveError::Page)
            }
        })
        .await
        .map_err(|e| e.to_string());
    }
    if matches!(name, "downloadBlockImage" | "downloadBlockFile") {
        let id = args.get("id").and_then(Value::as_str).ok_or("missing id")?;
        let block = read_direct("block", args, token).await?;
        return noko_plugin_notion_read::resolvers::download_block(
            &block,
            id,
            name == "downloadBlockImage",
            &CancellationToken::new(),
        )
        .await
        .map_err(|e| e.to_string());
    }
    read_direct(name, args, token).await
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
