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

fn standalone_options(
    args: Vec<String>,
    env: &mut noko_tool_kit::EnvMap,
) -> Result<Vec<String>, &'static str> {
    let workflow = env.contains_key("NOKO_PLUGIN_ID") || env.contains_key("NOKO_PLUGIN_EVENT_JSON");
    let mut rest = Vec::new();
    let mut roots = Vec::new();
    let mut working = None;
    let mut args = args.into_iter();
    while let Some(arg) = args.next() {
        if arg == "--working-dir" || arg == "--allow-read-root" {
            if workflow {
                return Err("policy_blocked");
            }
            let value = args
                .next()
                .filter(|value| !value.starts_with("--"))
                .ok_or("missing root path")?;
            let path = std::fs::canonicalize(value).map_err(|_| "invalid root path")?;
            if !path.is_dir() {
                return Err("invalid root path");
            }
            if arg == "--working-dir" {
                working = Some(path);
            } else {
                roots.push(path);
            }
        } else {
            rest.push(arg);
        }
    }
    if !workflow {
        let path = match working {
            Some(path) => path,
            None => std::env::current_dir().map_err(|_| "invalid working directory")?,
        };
        env.insert(
            "NOKO_WORKFLOW_WORKING_DIR".into(),
            path.to_str().ok_or("invalid working directory")?.into(),
        );
        if !roots.is_empty() {
            let joined = std::env::join_paths(&roots).map_err(|_| "invalid root path")?;
            env.insert(
                "NOKO_PLUGIN_ALLOWED_READ_ROOTS".into(),
                joined.to_str().ok_or("invalid root path")?.into(),
            );
        }
    }
    Ok(rest)
}

fn standalone_requested_roots(
    config: &mut serde_json::Map<String, Value>,
    env: &noko_tool_kit::EnvMap,
) {
    if !env.contains_key("NOKO_PLUGIN_ID")
        && !env.contains_key("NOKO_PLUGIN_EVENT_JSON")
        && !config.contains_key("localFileRoots")
        && let Some(roots) = env.get("NOKO_PLUGIN_ALLOWED_READ_ROOTS")
    {
        let paths: Vec<String> = std::env::split_paths(roots)
            .filter_map(|p| p.to_str().map(str::to_owned))
            .collect();
        config.insert("localFileRoots".into(), json!(paths));
    }
}

async fn request(name: String, args: Value, token: String, env: noko_tool_kit::EnvMap) -> Value {
    let Some(map) = args.as_object() else {
        return json!({"data":null,"errors":[{"message":"invalid arguments"}],"extensions":{}});
    };
    if name == "publishPage" {
        let arguments = map
            .get("arguments")
            .and_then(Value::as_object)
            .unwrap_or(map);
        let mut config = map
            .get("config")
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default();
        standalone_requested_roots(&mut config, &env);
        config.insert("operation".into(), json!("publishPage"));
        let operation = match noko_plugin_notion_write::legacy::parse_legacy(&config, arguments) {
            Ok(Some(op)) => op,
            _ => {
                return json!({"data":null,"errors":[{"message":"policy_blocked"}],"extensions":{}});
            }
        };
        if let noko_plugin_notion_write::legacy::LegacyOperation::Publish {
            arguments,
            roots,
            allow_attachments,
        } = operation
        {
            let roots = match noko_plugin_notion_write::confined_roots::ConfinedRoots::from_env(
                &env, &roots,
            ) {
                Ok(roots) => roots,
                Err(_) => {
                    return json!({"data":null,"errors":[{"message":"policy_blocked"}],"extensions":{}});
                }
            };
            return match noko_plugin_notion_write::publish_uploads::publish_page_with_attachments(
                &arguments,
                &roots,
                allow_attachments,
                &token,
                &CancellationToken::new(),
            )
            .await
            {
                Ok(value) => json!({"data":{"publishPage":value},"errors":[],"extensions":{}}),
                Err(noko_plugin_notion_write::publish::PublishError::Incomplete(failure)) => {
                    json!({"data":null,"errors":[{"message":failure.message}],"extensions":{"isRetryable":failure.is_retryable,"retryAfter":failure.retry_after,"effectOutcome":format!("{:?}", failure.effect_outcome)}})
                }
                Err(_) => {
                    json!({"data":null,"errors":[{"message":"publish failed"}],"extensions":{}})
                }
            };
        }
    }
    if name == "uploadLocalFile" {
        let arguments = map
            .get("arguments")
            .and_then(Value::as_object)
            .unwrap_or(map);
        let mut config = map
            .get("config")
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default();
        standalone_requested_roots(&mut config, &env);
        config.insert("operation".into(), json!("uploadLocalFile"));
        let operation = match noko_plugin_notion_write::legacy::parse_legacy(&config, arguments) {
            Ok(Some(op)) => op,
            _ => {
                return json!({"data":null,"errors":[{"message":"policy_blocked"}],"extensions":{}});
            }
        };
        if let noko_plugin_notion_write::legacy::LegacyOperation::Upload {
            path,
            arguments,
            roots,
        } = operation
        {
            let roots = match noko_plugin_notion_write::confined_roots::ConfinedRoots::from_env(
                &env, &roots,
            ) {
                Ok(roots) => roots,
                Err(_) => {
                    return json!({"data":null,"errors":[{"message":"policy_blocked"}],"extensions":{}});
                }
            };
            let options = noko_plugin_notion_write::uploads::UploadOptions {
                filename: arguments.get("filename").and_then(Value::as_str),
                content_type: arguments.get("contentType").and_then(Value::as_str),
                kind: arguments.get("kind").and_then(Value::as_str),
            };
            return match noko_plugin_notion_write::async_upload::upload_local_file_async(
                &roots,
                &path,
                options,
                &token,
                &CancellationToken::new(),
            )
            .await
            {
                Ok(upload) => {
                    json!({"data":{"uploadLocalFile":upload.sent},"errors":[],"extensions":{"fileUploadId":upload.file_upload_id,"filename":upload.filename,"contentType":upload.content_type,"sizeBytes":upload.size_bytes}})
                }
                Err(_) => {
                    json!({"data":null,"errors":[{"message":"upload failed"}],"extensions":{}})
                }
            };
        }
    }
    if noko_plugin_notion_core::catalog::operation(&name)
        .is_some_and(|op| op.kind == noko_plugin_notion_core::catalog::OperationKind::Mutation)
    {
        return match noko_plugin_notion_write::dispatch::execute_mutation(
            &name,
            map,
            &token,
            &CancellationToken::new(),
        )
        .await
        {
            Ok(value) => json!({"data":{name:value},"errors":[],"extensions":{}}),
            Err(_) => {
                json!({"data":null,"errors":[{"message":"provider mutation failed"}],"extensions":{}})
            }
        };
    }
    match read_operation(&name, map, &token).await {
        Ok(value) => json!({"data":{name:value},"errors":[],"extensions":{}}),
        Err(message) => json!({"data":null,"errors":[{"message":message}],"extensions":{}}),
    }
}

#[tokio::main]
async fn main() {
    let mut env: noko_tool_kit::EnvMap = std::env::vars().collect();
    let token = env.get("NOTION_API_KEY").cloned().unwrap_or_default();
    let args = match standalone_options(std::env::args().skip(1).collect(), &mut env) {
        Ok(args) => args,
        Err(error) => {
            eprintln!("{error}");
            std::process::exit(2);
        }
    };
    let dispatch_env = env.clone();
    let code = noko_plugin_notion_cli::run(NotionRole::Writer, &args, &env, move |name, args| {
        request(name, args, token.clone(), dispatch_env.clone())
    })
    .await;
    std::process::exit(code);
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn standalone_roots_reject_flag_shaped_values() {
        for option in ["--working-dir", "--allow-read-root"] {
            let mut env = noko_tool_kit::EnvMap::new();
            assert_eq!(
                standalone_options(vec![option.into(), "--other".into()], &mut env),
                Err("missing root path")
            );
        }
    }

    #[test]
    fn standalone_roots_are_explicit_and_workflow_fails_closed() {
        let root = tempfile::tempdir().unwrap();
        let path = root
            .path()
            .canonicalize()
            .unwrap()
            .to_str()
            .unwrap()
            .to_owned();
        let mut env = noko_tool_kit::EnvMap::new();
        let args = vec![
            "--working-dir".into(),
            path.clone(),
            "--allow-read-root".into(),
            path.clone(),
            "publishPage".into(),
        ];
        assert_eq!(
            standalone_options(args, &mut env).unwrap(),
            vec!["publishPage"]
        );
        assert_eq!(env.get("NOKO_WORKFLOW_WORKING_DIR"), Some(&path));
        let mut config = serde_json::Map::new();
        standalone_requested_roots(&mut config, &env);
        assert_eq!(config["localFileRoots"][0], path);
        let mut workflow = noko_tool_kit::EnvMap::new();
        workflow.insert("NOKO_PLUGIN_ID".into(), "notion".into());
        assert!(standalone_options(vec!["--working-dir".into(), path], &mut workflow).is_err());
        assert!(!workflow.contains_key("NOKO_WORKFLOW_WORKING_DIR"));
    }
    #[tokio::test]
    async fn legacy_operations_require_host_roots() {
        let env = noko_tool_kit::EnvMap::new();
        for (operation, arguments) in [
            ("uploadLocalFile", json!({"path":"x"})),
            ("publishPage", json!({"pageId":"page", "children":[]})),
        ] {
            let response = request(operation.into(), arguments, "token".into(), env.clone()).await;
            assert_eq!(response["errors"][0]["message"], "policy_blocked");
        }
    }
}
