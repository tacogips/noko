#![forbid(unsafe_code)]
//! Gmail mailbox and label mutations.

/// Access to production helpers for differential verification.
#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use std::{collections::HashSet, sync::Arc};

use http::Method;
use noko_plugin_gmail_core::context::{GmailCallContext, GmailCallError, GmailPath};
use noko_tool_kit::{
    catalog::{ArgDef, Operation, OperationKind, TypeRef},
    graphql::{Resolver, ResolverFuture, ResolverMap, runtime::ResolverError},
};
use serde_json::{Map, Value, json};

type Arguments = &'static [(&'static str, &'static str, bool)];
type OperationSpec = (&'static str, Arguments);
const ID: Arguments = &[("id", "String", true)];
const CONFIRMED_ID: Arguments = &[("id", "String", true), ("confirm", "Boolean", true)];
const LABELS: Arguments = &[
    ("id", "String", true),
    ("addLabelIds", "JSON", false),
    ("removeLabelIds", "JSON", false),
];
const OPS: &[OperationSpec] = &[
    ("modifyMessageLabels", LABELS),
    ("modifyThreadLabels", LABELS),
    (
        "batchModifyMessageLabels",
        &[
            ("ids", "JSON", true),
            ("addLabelIds", "JSON", false),
            ("removeLabelIds", "JSON", false),
        ],
    ),
    ("trashMessage", ID),
    ("untrashMessage", ID),
    ("trashThread", ID),
    ("untrashThread", ID),
    ("deleteMessage", CONFIRMED_ID),
    ("deleteThread", CONFIRMED_ID),
    (
        "batchDeleteMessages",
        &[("ids", "JSON", true), ("confirm", "Boolean", true)],
    ),
    ("createLabel", &[("label", "JSON", true)]),
    (
        "updateLabel",
        &[("id", "String", true), ("label", "JSON", true)],
    ),
    ("deleteLabel", ID),
];

/// Return the GraphQL operations provided by this crate.
#[must_use]
pub fn mailbox_catalog_entries() -> Vec<Operation> {
    OPS.iter()
        .map(|(name, args)| Operation {
            name: (*name).into(),
            kind: OperationKind::Mutation,
            description: None,
            args: args
                .iter()
                .map(|(name, ty, required)| {
                    let ty = TypeRef::Named((*ty).into());
                    ArgDef {
                        name: (*name).into(),
                        description: None,
                        ty: if *required {
                            TypeRef::NonNull(Box::new(ty))
                        } else {
                            ty
                        },
                        default_value: None,
                    }
                })
                .collect(),
            result_type: Some(TypeRef::Named("JSON".into())),
        })
        .collect()
}

fn identifier(value: &str) -> Result<&str, GmailCallError> {
    if value.is_empty()
        || !value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
    {
        return Err(GmailCallError::InvalidArgument);
    }
    Ok(value)
}
fn required_id<'a>(args: &'a Map<String, Value>, key: &str) -> Result<&'a str, GmailCallError> {
    identifier(
        args.get(key)
            .and_then(Value::as_str)
            .ok_or(GmailCallError::InvalidArgument)?,
    )
}
fn ids(
    args: &Map<String, Value>,
    key: &str,
    max: usize,
    required: bool,
) -> Result<Vec<String>, GmailCallError> {
    let Some(value) = args.get(key).filter(|v| !v.is_null()) else {
        return if required {
            Err(GmailCallError::InvalidArgument)
        } else {
            Ok(Vec::new())
        };
    };
    let items = value.as_array().ok_or(GmailCallError::InvalidArgument)?;
    if items.len() > max || (required && items.is_empty()) {
        return Err(GmailCallError::InvalidArgument);
    }
    let mut seen = HashSet::new();
    let mut result = Vec::with_capacity(items.len());
    for item in items {
        let id = identifier(item.as_str().ok_or(GmailCallError::InvalidArgument)?)?;
        if !seen.insert(id) {
            return Err(GmailCallError::InvalidArgument);
        }
        result.push(id.to_owned());
    }
    Ok(result)
}
fn label_body(args: &Map<String, Value>) -> Result<Value, GmailCallError> {
    let add = ids(args, "addLabelIds", 100, false)?;
    let remove = ids(args, "removeLabelIds", 100, false)?;
    if add.iter().any(|id| remove.contains(id)) {
        return Err(GmailCallError::InvalidArgument);
    }
    Ok(json!({"addLabelIds": add, "removeLabelIds": remove}))
}
fn confirm(args: &Map<String, Value>) -> Result<(), GmailCallError> {
    if args.get("confirm").and_then(Value::as_bool) == Some(true) {
        Ok(())
    } else {
        Err(GmailCallError::InvalidArgument)
    }
}
fn label(args: &Map<String, Value>) -> Result<Value, GmailCallError> {
    args.get("label")
        .filter(|v| v.is_object())
        .cloned()
        .ok_or(GmailCallError::InvalidArgument)
}
fn system_label(id: &str) -> bool {
    id.starts_with("CATEGORY_")
        || matches!(
            id,
            "INBOX"
                | "SPAM"
                | "TRASH"
                | "UNREAD"
                | "STARRED"
                | "IMPORTANT"
                | "SENT"
                | "DRAFT"
                | "CHAT"
                | "ALL_MAIL"
        )
}
fn route(segments: &[&str]) -> Result<Vec<String>, GmailCallError> {
    let mut result = Vec::with_capacity(segments.len());
    for segment in segments {
        identifier(segment)?;
        result.push((*segment).to_owned());
    }
    Ok(result)
}

/// Plan a validated mailbox request without dispatching it.
#[doc(hidden)]
fn plan_segments(
    name: &str,
    args: &Map<String, Value>,
) -> Result<(Method, Vec<String>, Option<Value>), GmailCallError> {
    let request = match name {
        "modifyMessageLabels" | "modifyThreadLabels" => {
            let collection = if name == "modifyMessageLabels" {
                "messages"
            } else {
                "threads"
            };
            (
                Method::POST,
                route(&[collection, required_id(args, "id")?, "modify"])?,
                Some(label_body(args)?),
            )
        }
        "batchModifyMessageLabels" => {
            let mut body = label_body(args)?;
            body["ids"] = json!(ids(args, "ids", 1000, true)?);
            (
                Method::POST,
                route(&["messages", "batchModify"])?,
                Some(body),
            )
        }
        "trashMessage" | "untrashMessage" | "trashThread" | "untrashThread" => {
            let collection = if name.ends_with("Message") {
                "messages"
            } else {
                "threads"
            };
            let action = if name.starts_with("untrash") {
                "untrash"
            } else {
                "trash"
            };
            (
                Method::POST,
                route(&[collection, required_id(args, "id")?, action])?,
                None,
            )
        }
        "deleteMessage" | "deleteThread" => {
            confirm(args)?;
            let collection = if name == "deleteMessage" {
                "messages"
            } else {
                "threads"
            };
            (
                Method::DELETE,
                route(&[collection, required_id(args, "id")?])?,
                None,
            )
        }
        "batchDeleteMessages" => {
            confirm(args)?;
            (
                Method::POST,
                route(&["messages", "batchDelete"])?,
                Some(json!({"ids": ids(args, "ids", 1000, true)?})),
            )
        }
        "createLabel" => (Method::POST, route(&["labels"])?, Some(label(args)?)),
        "updateLabel" => {
            let id = required_id(args, "id")?;
            if system_label(id) {
                return Err(GmailCallError::SystemLabel);
            }
            (Method::PATCH, route(&["labels", id])?, Some(label(args)?))
        }
        "deleteLabel" => {
            let id = required_id(args, "id")?;
            if system_label(id) {
                return Err(GmailCallError::SystemLabel);
            }
            (Method::DELETE, route(&["labels", id])?, None)
        }
        _ => return Err(GmailCallError::InvalidArgument),
    };
    Ok(request)
}

/// Plan a validated mailbox request without dispatching it.
#[doc(hidden)]
pub fn plan_mailbox_mutation(
    name: &str,
    args: &Map<String, Value>,
) -> Result<(Method, String, Option<Value>), GmailCallError> {
    let (method, segments, body) = plan_segments(name, args)?;
    Ok((method, segments.join("/"), body))
}

/// Execute one mailbox operation after validating its arguments.
pub async fn execute_mailbox_mutation(
    name: &str,
    ctx: &GmailCallContext,
    args: &Map<String, Value>,
) -> Result<Value, GmailCallError> {
    let (method, path, body) = plan_segments(name, args)?;
    let mut segments = path.iter().map(String::as_str);
    let first = segments.next().ok_or(GmailCallError::InvalidArgument)?;
    let route = segments.try_fold(GmailPath::new(first)?, GmailPath::segment)?;
    ctx.mutate_json(method, &route, body).await
}

struct MailboxResolver {
    name: &'static str,
    ctx: Arc<GmailCallContext>,
}
impl Resolver for MailboxResolver {
    fn resolve(&self, args: Map<String, Value>) -> ResolverFuture<'_> {
        Box::pin(async move {
            execute_mailbox_mutation(self.name, &self.ctx, &args)
                .await
                .map_err(|error| ResolverError {
                    message: error.to_string(),
                    published: true,
                })
        })
    }
}
/// Register every mailbox mutation with the shared resolver map.
pub fn register_mailbox_resolvers(resolvers: &mut ResolverMap, ctx: Arc<GmailCallContext>) {
    for (name, _) in OPS {
        resolvers.insert(
            (OperationKind::Mutation, (*name).into()),
            Arc::new(MailboxResolver {
                name,
                ctx: Arc::clone(&ctx),
            }),
        );
    }
}
