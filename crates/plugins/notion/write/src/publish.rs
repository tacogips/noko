//! Fail-closed asynchronous page publishing for directly representable blocks.
use crate::chunking::{notion_block_chunks, strip_deep_notion_children};
use crate::dispatch::{DispatchError, execute_mutation};
use crate::legacy::{PublishFailure, publish_failure};
use noko_httpx::Outcome;
use serde_json::{Map, Value, json};
use std::{collections::VecDeque, future::Future};
use tokio_util::sync::CancellationToken;

/// Failure before or after a provider mutation.
#[derive(Debug)]
pub enum PublishError {
    Policy(&'static str),
    Provider(DispatchError),
    Incomplete(PublishFailure),
}

fn has_local_file(value: &Value) -> bool {
    match value {
        Value::Object(map) => map.contains_key("local_file") || map.values().any(has_local_file),
        Value::Array(values) => values.iter().any(has_local_file),
        _ => false,
    }
}

/// Publish directly representable native blocks through the Notion provider.
/// Unsupported attachments, path creation and deferred nested blocks fail before mutation.
pub async fn publish_page(
    arguments: &Map<String, Value>,
    token: &str,
    cancel: &CancellationToken,
) -> Result<Value, PublishError> {
    publish_with(arguments, |name, args| async move {
        if name == "findChildPage" {
            let parent = args
                .get("parentId")
                .and_then(Value::as_str)
                .ok_or_else(missing_id_error)?;
            let title = args
                .get("title")
                .and_then(Value::as_str)
                .ok_or_else(missing_id_error)?;
            noko_plugin_notion_read::resolvers::find_child_page(
                parent,
                title,
                |parent, cursor| async move {
                    let mut input = json!({"id":parent,"pageSize":100})
                        .as_object()
                        .cloned()
                        .unwrap_or_default();
                    if let Some(cursor) = cursor {
                        input.insert("startCursor".into(), cursor.into());
                    }
                    let plan = noko_plugin_notion_read::build_request("blockChildren", &input)
                        .map_err(|_| noko_plugin_notion_read::resolvers::ResolveError::Invalid)?;
                    let request = noko_plugin_notion_core::transport::notion_request(
                        plan.method,
                        &plan.path,
                        plan.body.as_ref(),
                        token,
                    )
                    .map_err(|_| noko_plugin_notion_read::resolvers::ResolveError::Invalid)?;
                    crate::dispatch::execute_request(request, cancel)
                        .await
                        .map_err(|error| {
                            noko_plugin_notion_read::resolvers::ResolveError::Page(error.message)
                        })
                },
            )
            .await
            .map_err(|_| missing_id_error())
        } else if name == "blockChildren" {
            let plan = noko_plugin_notion_read::build_request(&name, &args)
                .map_err(|_| missing_id_error())?;
            let request = noko_plugin_notion_core::transport::notion_request(
                plan.method,
                &plan.path,
                plan.body.as_ref(),
                token,
            )
            .map_err(|_| missing_id_error())?;
            crate::dispatch::execute_request(request, cancel).await
        } else {
            execute_mutation(&name, &args, token, cancel).await
        }
    })
    .await
}

/// Execute publishing with an injected asynchronous provider, useful for testing.
pub async fn publish_with<F, Fut>(
    arguments: &Map<String, Value>,
    mut execute: F,
) -> Result<Value, PublishError>
where
    F: FnMut(String, Map<String, Value>) -> Fut,
    Fut: Future<Output = Result<Value, DispatchError>>,
{
    let blocks = arguments
        .get("children")
        .and_then(Value::as_array)
        .cloned()
        .ok_or(PublishError::Policy("children must be an array"))?;
    let blocks = crate::normalize::normalize_blocks(blocks).map_err(PublishError::Policy)?;
    if has_local_file(&Value::Array(blocks.clone())) {
        return Err(PublishError::Policy("local attachments are unavailable"));
    }
    let path = match arguments.get("path") {
        None => Vec::new(),
        Some(Value::Array(items)) if items.len() < 10 => items
            .iter()
            .map(|item| {
                item.as_str()
                    .filter(|s| !s.is_empty() && s.chars().count() <= 2_000)
                    .map(str::to_owned)
                    .ok_or(PublishError::Policy("invalid page path"))
            })
            .collect::<Result<Vec<_>, _>>()?,
        Some(_) => return Err(PublishError::Policy("invalid page path")),
    };
    let mut preflight = blocks.clone();
    let _ = strip_deep_notion_children(&mut preflight);
    let _ = notion_block_chunks(preflight).map_err(PublishError::Policy)?;
    let existing = arguments
        .get("pageId")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty());
    let mut succeeded = false;
    let (page_id, url) = if let Some(id) = existing {
        (id.to_owned(), String::new())
    } else {
        let parent = arguments
            .get("parentId")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .ok_or(PublishError::Policy("parentId is required"))?;
        let title = arguments
            .get("title")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .ok_or(PublishError::Policy("title is required"))?;
        let mut path_parent = parent.to_owned();
        for component in &path {
            let query = json!({"parentId":path_parent,"title":component})
                .as_object()
                .cloned()
                .unwrap_or_default();
            let found = match execute("findChildPage".into(), query).await {
                Ok(found) => found,
                Err(error) if succeeded => {
                    return Err(PublishError::Incomplete(publish_failure(
                        &path_parent,
                        &Map::new(),
                        &error.message,
                        true,
                        false,
                        None,
                        Outcome::Unknown,
                    )));
                }
                Err(error) => return Err(PublishError::Provider(error)),
            };
            if let Some(id) = found.get("id").and_then(Value::as_str) {
                path_parent = id.to_owned();
                continue;
            }
            let body = json!({"parent":{"page_id":path_parent},"properties":{"title":{"type":"title","title":[{"text":{"content":component}}]}}});
            let result = execute(
                "createPage".into(),
                body.as_object().cloned().unwrap_or_default(),
            )
            .await;
            let created = match result {
                Ok(created) => created,
                Err(error) if succeeded => {
                    return Err(PublishError::Incomplete(publish_failure(
                        &path_parent,
                        &Map::new(),
                        &error.message,
                        true,
                        false,
                        None,
                        Outcome::Unknown,
                    )));
                }
                Err(error) => return Err(PublishError::Provider(error)),
            };
            succeeded = true;
            path_parent = created
                .get("id")
                .and_then(Value::as_str)
                .filter(|id| !id.is_empty())
                .ok_or_else(|| PublishError::Provider(missing_id_error()))?
                .to_owned();
        }
        let body = json!({"parent":{"page_id":path_parent},"properties":{"title":{"type":"title","title":[{"text":{"content":title}}]}}});
        let page = execute(
            "createPage".into(),
            body.as_object()
                .cloned()
                .ok_or(PublishError::Policy("invalid page"))?,
        )
        .await
        .map_err(|error| {
            if succeeded {
                PublishError::Incomplete(publish_failure(
                    &path_parent,
                    &Map::new(),
                    &error.message,
                    true,
                    false,
                    None,
                    Outcome::Unknown,
                ))
            } else {
                PublishError::Provider(error)
            }
        })?;
        succeeded = true;
        let id = page
            .get("id")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| PublishError::Provider(missing_id_error()))?;
        (
            id.to_owned(),
            page.get("url")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned(),
        )
    };
    let mut requests = 0usize;
    let mut created_blocks = 0usize;
    let mut jobs = VecDeque::from([(page_id.clone(), blocks)]);
    while let Some((parent, mut children)) = jobs.pop_front() {
        let deferred = strip_deep_notion_children(&mut children);
        let chunks = notion_block_chunks(children).map_err(PublishError::Policy)?;
        let mut ids = Vec::new();
        for chunk in chunks {
            let count = chunk.len();
            let payload = json!({"blockId":parent,"children":chunk});
            let args = payload
                .as_object()
                .cloned()
                .ok_or(PublishError::Policy("invalid blocks"))?;
            let response = match execute("appendBlocks".into(), args).await {
                Ok(response) => response,
                Err(error) => {
                    let details = json!({"url":url,"parentId":arguments.get("parentId"),"uploadedFiles":[],"failedUploads":[],"appendRequests":requests,"blocks":created_blocks});
                    return Err(PublishError::Incomplete(publish_failure(
                        &page_id,
                        &details.as_object().cloned().unwrap_or_default(),
                        &error.message,
                        succeeded,
                        error.retryable,
                        error.retry_after.map(u64::from),
                        error.outcome,
                    )));
                }
            };
            succeeded = true;
            requests += 1;
            created_blocks += count;
            if !deferred.is_empty() {
                let result = response
                    .get("results")
                    .and_then(Value::as_array)
                    .ok_or_else(|| {
                        PublishError::Incomplete(publish_failure(
                            &page_id,
                            &Map::new(),
                            "append response has no block identifiers",
                            true,
                            false,
                            None,
                            Outcome::Unknown,
                        ))
                    })?;
                if result.len() != count {
                    return Err(PublishError::Incomplete(publish_failure(
                        &page_id,
                        &Map::new(),
                        "append response has incomplete block identifiers",
                        true,
                        false,
                        None,
                        Outcome::Unknown,
                    )));
                }
                for item in result {
                    let id = item
                        .get("id")
                        .and_then(Value::as_str)
                        .filter(|id| uuid::Uuid::parse_str(id).is_ok())
                        .ok_or_else(|| {
                            PublishError::Incomplete(publish_failure(
                                &page_id,
                                &Map::new(),
                                "append response has invalid block identifier",
                                true,
                                false,
                                None,
                                Outcome::Unknown,
                            ))
                        })?;
                    ids.push(id.to_owned());
                }
            }
        }
        for item in deferred {
            let mut id = ids.get(item.parent_path[0]).cloned().ok_or_else(|| {
                PublishError::Incomplete(publish_failure(
                    &page_id,
                    &Map::new(),
                    "missing deferred parent",
                    true,
                    false,
                    None,
                    Outcome::Unknown,
                ))
            })?;
            for index in item.parent_path.iter().skip(1) {
                let mut cursor: Option<String> = None;
                let mut found = None;
                let mut offset = 0;
                for _ in 0..100 {
                    let mut args = json!({"id":id,"pageSize":100})
                        .as_object()
                        .cloned()
                        .unwrap_or_default();
                    if let Some(value) = cursor.take() {
                        args.insert("startCursor".into(), value.into());
                    }
                    let response =
                        execute("blockChildren".into(), args)
                            .await
                            .map_err(|error| {
                                PublishError::Incomplete(publish_failure(
                                    &page_id,
                                    &Map::new(),
                                    &error.message,
                                    true,
                                    false,
                                    None,
                                    Outcome::Unknown,
                                ))
                            })?;
                    let results = response
                        .get("results")
                        .and_then(Value::as_array)
                        .ok_or_else(|| {
                            PublishError::Incomplete(publish_failure(
                                &page_id,
                                &Map::new(),
                                "invalid child listing",
                                true,
                                false,
                                None,
                                Outcome::Unknown,
                            ))
                        })?;
                    if *index >= offset && *index < offset + results.len() {
                        found = results[*index - offset]
                            .get("id")
                            .and_then(Value::as_str)
                            .filter(|id| uuid::Uuid::parse_str(id).is_ok())
                            .map(str::to_owned);
                        break;
                    }
                    offset += results.len();
                    if response.get("has_more").and_then(Value::as_bool) != Some(true) {
                        break;
                    }
                    cursor = response
                        .get("next_cursor")
                        .and_then(Value::as_str)
                        .map(str::to_owned);
                    if cursor.is_none() {
                        break;
                    }
                }
                id = found.ok_or_else(|| {
                    PublishError::Incomplete(publish_failure(
                        &page_id,
                        &Map::new(),
                        "cannot resolve deferred parent",
                        true,
                        false,
                        None,
                        Outcome::Unknown,
                    ))
                })?;
            }
            jobs.push_back((id, item.children));
        }
    }
    Ok(
        json!({"pageId":page_id,"url":url,"parentId":arguments.get("parentId"),"uploadedFiles":[],"failedUploads":[],"appendRequests":requests,"blocks":created_blocks}),
    )
}

/// Build a non-retryable error when provider success does not provide a page ID.
#[must_use]
pub fn missing_id_error() -> DispatchError {
    DispatchError {
        message: "created page response has no identifier".into(),
        outcome: Outcome::Unknown,
        retryable: false,
        retry_after: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    #[tokio::test]
    async fn successful_create_followed_by_failure_is_nonretryable() {
        let calls = Arc::new(AtomicUsize::new(0));
        let captured = calls.clone();
        let args = json!({"parentId":"parent","title":"title","children":[{"type":"paragraph","paragraph":{"rich_text":[]}}]})
            .as_object()
            .unwrap()
            .clone();
        let result = publish_with(&args, move |_, _| {
            let count = captured.fetch_add(1, Ordering::SeqCst);
            async move {
                if count == 0 {
                    Ok(json!({"id":"page"}))
                } else {
                    Err(DispatchError {
                        message: "failed".into(),
                        outcome: Outcome::Rejected,
                        retryable: true,
                        retry_after: Some(1),
                    })
                }
            }
        })
        .await;
        match result {
            Err(PublishError::Incomplete(failure)) => {
                assert!(!failure.is_retryable);
                assert_eq!(failure.effect_outcome, Outcome::Unknown);
                assert!(failure.message.contains("\"pageId\":\"page\""));
            }
            _ => panic!("expected partial failure"),
        }
        assert_eq!(calls.load(Ordering::SeqCst), 2);
    }
    #[tokio::test]
    async fn local_files_fail_before_any_mutation() {
        let args = json!({"pageId":"page","children":[{"local_file":{"path":"file"}}]})
            .as_object()
            .unwrap()
            .clone();
        let result = publish_with(&args, |_, _| async {
            panic!("must not call provider");
            #[allow(unreachable_code)]
            Ok(json!({}))
        })
        .await;
        assert!(matches!(result, Err(PublishError::Policy(_))));
    }
    #[tokio::test]
    async fn deferred_children_are_resolved_and_appended() {
        let calls = Arc::new(AtomicUsize::new(0));
        let captured = calls.clone();
        let id = "00000000-0000-4000-8000-000000000001";
        let leaf = json!({"type":"paragraph","paragraph":{"children":[{"type":"paragraph","paragraph":{"rich_text":[]}}]}});
        let args = json!({"pageId":id,"children":[{"type":"paragraph","paragraph":{"children":[{"type":"paragraph","paragraph":{"children":[leaf]}}]}}]}).as_object().unwrap().clone();
        let result = publish_with(&args, move |name, _| {
            captured.fetch_add(1, Ordering::SeqCst);
            async move {
                if name == "blockChildren" {
                    Ok(json!({"results":[{"id":id}],"has_more":false}))
                } else {
                    Ok(json!({"results":[{"id":id}]}))
                }
            }
        })
        .await;
        assert!(result.is_ok());
        assert_eq!(calls.load(Ordering::SeqCst), 4);
    }
}
