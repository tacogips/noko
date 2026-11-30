#![forbid(unsafe_code)]

use std::time::Duration;

use noko_plugin_x_cli::{Outcome, Tier};
use serde_json::json;

fn error(code: i32, name: &str) -> Outcome {
    Outcome {
        code,
        output: json!({"ok": false, "error": {"code": name}}),
    }
}

async fn run_writer(args: &[String]) -> Outcome {
    let mut positional = Vec::new();
    let mut token = None;
    let mut timeout = 30_000_u64;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--json" | "--pretty" => i += 1,
            "--version" => {
                positional.push(args[i].clone());
                i += 1;
            }
            value if value.starts_with("--token=") => {
                token = Some(value["--token=".len()..].to_owned());
                i += 1;
            }
            "--token" | "--timeout-ms" | "--retry" | "--trace-id" | "--retry-backoff"
            | "--retry-base-ms" | "--retry-max-ms" | "--media-root-dir" => {
                let Some(value) = args.get(i + 1) else {
                    return error(2, "VALIDATION_ERROR");
                };
                match args[i].as_str() {
                    "--token" if value.starts_with("--") => return error(2, "VALIDATION_ERROR"),
                    "--token" => token = Some(value.clone()),
                    "--timeout-ms" => match value.parse::<u64>() {
                        Ok(value) if (1..=300_000).contains(&value) => timeout = value,
                        _ => return error(2, "VALIDATION_ERROR"),
                    },
                    "--retry" if value.parse::<u32>().is_err() => {
                        return error(2, "VALIDATION_ERROR");
                    }
                    _ => {}
                }
                i += 2;
            }
            value if value.starts_with("--") => return error(2, "VALIDATION_ERROR"),
            _ => {
                positional.push(args[i].clone());
                i += 1;
            }
        }
    }
    if positional.first().map(String::as_str) != Some("graphql") {
        return noko_plugin_x_cli::run(Tier::Writer, args);
    }
    if positional.len() != 3 || positional[1] != "query" {
        return error(2, "VALIDATION_ERROR");
    }
    let input = &positional[2];
    if input.len() > 262_144 {
        return error(2, "VALIDATION_ERROR");
    }
    let mut variables = json!({});
    let document = if input.trim_start().starts_with('{') {
        let Ok(serde_json::Value::Object(mut envelope)) = serde_json::from_str(input) else {
            return error(2, "VALIDATION_ERROR");
        };
        let Some(serde_json::Value::String(document)) = envelope.remove("query") else {
            return error(2, "VALIDATION_ERROR");
        };
        variables = envelope.remove("variables").unwrap_or_else(|| json!({}));
        if !envelope.is_empty() || !(variables.is_object() || variables.is_null()) {
            return error(2, "VALIDATION_ERROR");
        }
        document
    } else {
        input.clone()
    };
    match noko_plugin_x_core::gqlscan::scan(&document) {
        Ok(noko_plugin_x_core::gqlscan::OperationKind::Query) => return error(10, "UNSUPPORTED"),
        Ok(noko_plugin_x_core::gqlscan::OperationKind::Mutation) => {}
        Err(_) => return error(2, "VALIDATION_ERROR"),
    }
    let mutation = match noko_plugin_x_write::runtime::decode_mutation(&document, &variables) {
        Ok(value) => value,
        Err(_) => return error(2, "VALIDATION_ERROR"),
    };
    let token = token.or_else(|| {
        if matches!(
            &mutation.mutation,
            noko_plugin_x_write::runtime::DecodedAction::StreamRules(..)
        ) {
            std::env::var("X_GW_APP_TOKEN")
                .ok()
                .filter(|value| !value.trim().is_empty())
                .or_else(|| std::env::var("X_GW_TOKEN").ok())
        } else {
            std::env::var("X_GW_TOKEN").ok()
        }
    });
    let token = if matches!(
        &mutation.mutation,
        noko_plugin_x_write::runtime::DecodedAction::StreamRules(..)
    ) {
        token.map(|value| value.trim().to_owned())
    } else {
        token
    };
    let token = token.filter(|value| !value.trim().is_empty());
    let oauth1 = if !mutation.attachments.is_empty() && token.is_none() {
        match (
            std::env::var("X_GW_CONSUMER_KEY"),
            std::env::var("X_GW_CONSUMER_SECRET"),
            std::env::var("X_GW_ACCESS_TOKEN"),
            std::env::var("X_GW_ACCESS_TOKEN_SECRET"),
        ) {
            (Ok(consumer_key), Ok(consumer_secret), Ok(access_token), Ok(access_secret)) => {
                Some(noko_plugin_x_write::oauth1::Credentials {
                    consumer_key,
                    consumer_secret,
                    access_token,
                    access_secret,
                })
            }
            _ => None,
        }
    } else {
        None
    };
    if token.is_none() && oauth1.is_none() {
        return error(3, "AUTH_MISSING");
    }
    let token = token.unwrap_or_default();
    let base = std::env::var("NOKO_X_API_BASE_URL").unwrap_or_else(|_| "https://api.x.com".into());
    let duration = Duration::from_millis(timeout);
    let media_ids = if mutation.attachments.is_empty() {
        Vec::new()
    } else {
        let roots = std::env::var("NOKO_PLUGIN_ALLOWED_READ_ROOTS").ok();
        let direct_message = matches!(
            &mutation.mutation,
            noko_plugin_x_write::runtime::DecodedAction::DirectMessage(_)
        );
        let uploaded = if let Some(credentials) = &oauth1 {
            if direct_message {
                noko_plugin_x_write::attachments::upload_oauth1(
                    &mutation.attachments,
                    roots.as_deref(),
                    &base,
                    credentials,
                    duration,
                )
                .await
            } else {
                let upload_base = if base == "https://api.x.com" {
                    "https://upload.twitter.com"
                } else {
                    base.as_str()
                };
                noko_plugin_x_write::oauth1::upload_posts(
                    &mutation.attachments,
                    roots.as_deref(),
                    upload_base,
                    credentials,
                    duration,
                )
                .await
            }
        } else {
            noko_plugin_x_write::attachments::upload_bearer(
                &mutation.attachments,
                roots.as_deref(),
                &base,
                &token,
                duration,
                direct_message,
            )
            .await
        };
        match uploaded {
            Ok(ids) => ids,
            Err(code) => return error(code.exit_code(), code.as_str()),
        }
    };
    let result = match &mutation.mutation {
        noko_plugin_x_write::runtime::DecodedAction::StreamRules(operation, selection) => {
            match noko_plugin_x_write::runtime::execute_request(
                operation.request(),
                &base,
                &token,
                duration,
            )
            .await
            {
                Ok(response) => Ok(json!({"data": operation.project(&response, selection)})),
                Err(code) => Err(code),
            }
        }
        noko_plugin_x_write::runtime::DecodedAction::Post(post) => {
            if media_ids.is_empty() {
                noko_plugin_x_write::runtime::execute(post, &base, &token, duration).await
            } else {
                let mut request = match post.request() {
                    Ok(request) => request,
                    Err(_) => return error(2, "VALIDATION_ERROR"),
                };
                if let Some(serde_json::Value::Object(body)) = &mut request.body {
                    body.insert("media".into(), json!({"media_ids":media_ids}));
                }
                if let Some(credentials) = &oauth1 {
                    let body = match serde_json::to_vec(&request.body) {
                        Ok(body) => body,
                        Err(_) => return error(10, "INTERNAL_ERROR"),
                    };
                    noko_plugin_x_write::oauth1::request(
                        &base,
                        credentials,
                        duration,
                        request.method,
                        &request.path,
                        (&[], &[]),
                        (Some("application/json"), body),
                    )
                    .await
                } else {
                    noko_plugin_x_write::runtime::execute_request(request, &base, &token, duration)
                        .await
                }
            }
        }
        noko_plugin_x_write::runtime::DecodedAction::List(list) => {
            if list.is_relationship() {
                list.execute_relationship(&base, &token, duration)
                    .await
                    .map(|data| json!({"data": data}))
            } else {
                match list.request() {
                    Ok(request) => match noko_plugin_x_write::runtime::execute_request(
                        request, &base, &token, duration,
                    )
                    .await
                    {
                        Ok(response) => list.project(&response).map(|data| json!({"data": data})),
                        Err(code) => Err(code),
                    },
                    Err(code) => Err(code),
                }
            }
        }
        noko_plugin_x_write::runtime::DecodedAction::Social(social) => social
            .execute(&base, &token, duration)
            .await
            .map(|data| json!({"data": data})),
        noko_plugin_x_write::runtime::DecodedAction::DirectMessage(message) => {
            let mut request = message.request();
            if !media_ids.is_empty() {
                let attachments: Vec<_> =
                    media_ids.iter().map(|id| json!({"media_id":id})).collect();
                if let Some(serde_json::Value::Object(body)) = &mut request.body {
                    let destination =
                        if let Some(serde_json::Value::Object(message)) = body.get_mut("message") {
                            message
                        } else {
                            body
                        };
                    destination.insert("attachments".into(), json!(attachments));
                }
            }
            let response = if let Some(credentials) = &oauth1 {
                let body = match serde_json::to_vec(&request.body) {
                    Ok(body) => body,
                    Err(_) => return error(10, "INTERNAL_ERROR"),
                };
                noko_plugin_x_write::oauth1::request(
                    &base,
                    credentials,
                    duration,
                    request.method,
                    &request.path,
                    (&[], &[]),
                    (Some("application/json"), body),
                )
                .await
            } else {
                noko_plugin_x_write::runtime::execute_request(request, &base, &token, duration)
                    .await
            };
            match response {
                Ok(response) => message.project(&response).map(|data| json!({"data": data})),
                Err(code) => Err(code),
            }
        }
        noko_plugin_x_write::runtime::DecodedAction::Media(operation) => {
            let roots = std::env::var("NOKO_PLUGIN_ALLOWED_READ_ROOTS").ok();
            operation
                .execute(roots.as_deref(), &base, &token, duration)
                .await
                .map(|data| json!({"data": data}))
        }
        noko_plugin_x_write::runtime::DecodedAction::Article(operation) => {
            match noko_plugin_x_write::runtime::execute_request(
                operation.request(),
                &base,
                &token,
                duration,
            )
            .await
            {
                Ok(response) => Ok(json!({"data": operation.project(&response)})),
                Err(code) => Err(code),
            }
        }
        noko_plugin_x_write::runtime::DecodedAction::OpenApi(operation) => {
            match operation.request() {
                Ok(request) => match noko_plugin_x_write::runtime::execute_request(
                    request, &base, &token, duration,
                )
                .await
                {
                    Ok(response) => Ok(json!({"data": operation.project(&response)})),
                    Err(code) => Err(code),
                },
                Err(code) => Err(code),
            }
        }
    };
    match result {
        Ok(value) => {
            if matches!(
                &mutation.mutation,
                noko_plugin_x_write::runtime::DecodedAction::StreamRules(..)
            ) {
                return Outcome {
                    code: 0,
                    output: json!({"ok": true, "data": {"data": {mutation.field: value["data"].clone()}}}),
                };
            }
            let Some(data) = value.get("data").and_then(serde_json::Value::as_object) else {
                return error(9, "UPSTREAM_FAILURE");
            };
            let mut projected = serde_json::Map::new();
            for key in &mutation.selection {
                let Some(item) = data.get(key) else {
                    return error(9, "UPSTREAM_FAILURE");
                };
                let direct_message = matches!(
                    &mutation.mutation,
                    noko_plugin_x_write::runtime::DecodedAction::DirectMessage(_)
                );
                let valid = match key.as_str() {
                    "payload"
                        if matches!(
                            &mutation.mutation,
                            noko_plugin_x_write::runtime::DecodedAction::OpenApi(_)
                                | noko_plugin_x_write::runtime::DecodedAction::Media(_)
                        ) =>
                    {
                        true
                    }
                    "text" if direct_message => item.is_string() || item.is_null(),
                    "id" | "text" | "name" | "title" | "postId" => item.is_string(),
                    "eventType" => item.is_string(),
                    "createdAt" | "conversationId" | "senderId" => {
                        item.is_string() || item.is_null()
                    }
                    "participantIds"
                    | "referencedPostIds"
                    | "attachmentMediaKeys"
                    | "attachmentCardIds" => {
                        item.is_null()
                            || item
                                .as_array()
                                .is_some_and(|items| items.iter().all(serde_json::Value::is_string))
                    }
                    "description" => item.is_string() || item.is_null(),
                    "private" => item.is_boolean() || item.is_null(),
                    _ => item.is_boolean(),
                };
                if !valid {
                    return error(9, "UPSTREAM_FAILURE");
                }
                projected.insert(key.clone(), item.clone());
            }
            Outcome {
                code: 0,
                output: json!({"ok": true, "data": {"data": {mutation.field: projected}}}),
            }
        }
        Err(code) => error(code.exit_code(), code.as_str()),
    }
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let result = run_writer(&args).await;
    if result.code == 0 {
        println!("{}", result.output);
    } else {
        eprintln!("{}", result.output);
    }
    std::process::exit(result.code);
}
