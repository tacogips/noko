#![forbid(unsafe_code)]
//! Bounded Gmail message ingestion.

/// Access to production helpers for differential verification.
#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use std::{path::Path, sync::Arc};

use base64::{
    Engine as _,
    engine::general_purpose::{URL_SAFE, URL_SAFE_NO_PAD},
};
use http::Method;
use noko_plugin_gmail_core::context::{GmailCallContext, GmailCallError, GmailPath};
use noko_tool_kit::{
    catalog::{ArgDef, Operation, OperationKind, TypeRef},
    graphql::{Resolver, ResolverFuture, ResolverMap, runtime::ResolverError},
};
use serde_json::{Map, Value, json};

const MAX_BYTES: usize = 25 * 1024 * 1024;
const JSON_LIMIT: usize = 5 * 1024 * 1024;
const ARGUMENTS: &[(&str, &str)] = &[
    ("raw", "String"),
    ("filePath", "String"),
    ("labelIds", "JSON"),
    ("threadId", "String"),
    ("internalDateSource", "String"),
    ("neverMarkSpam", "Boolean"),
    ("processForCalendar", "Boolean"),
    ("deleted", "Boolean"),
];

/// A host-provided reader responsible for confining paths to its authorized root.
/// Implementations must reject reads exceeding `max_bytes` without buffering more.
pub trait ConfinedReader: Send + Sync {
    fn read(&self, path: &Path, max_bytes: usize) -> Result<Vec<u8>, GmailCallError>;
}

/// Catalog entries for the two message ingestion operations.
#[must_use]
pub fn ingest_catalog_entries() -> Vec<Operation> {
    ["importMessage", "insertMessage"]
        .into_iter()
        .map(|name| Operation {
            name: name.into(),
            kind: OperationKind::Mutation,
            description: None,
            args: ARGUMENTS
                .iter()
                .filter(|(arg, _)| {
                    name == "importMessage"
                        || !matches!(*arg, "neverMarkSpam" | "processForCalendar")
                })
                .map(|(name, ty)| ArgDef {
                    name: (*name).into(),
                    description: None,
                    ty: TypeRef::Named((*ty).into()),
                    default_value: None,
                })
                .collect(),
            result_type: Some(TypeRef::Named("JSON".into())),
        })
        .collect()
}

fn valid_id(value: &str) -> Result<&str, GmailCallError> {
    if value.is_empty()
        || !value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
    {
        Err(GmailCallError::InvalidArgument)
    } else {
        Ok(value)
    }
}

/// A fully validated request, before any network activity.
#[derive(Debug)]
pub struct IngestPlan {
    pub action: &'static str,
    pub query: Vec<(&'static str, &'static str)>,
    pub upload: bool,
    pub content_type: String,
    pub body: Vec<u8>,
    pub metadata: Option<Value>,
}

/// Validate inputs and construct the complete request body and query.
pub fn plan_ingest_mutation(
    name: &str,
    args: &Map<String, Value>,
    reader: Option<&dyn ConfinedReader>,
) -> Result<IngestPlan, GmailCallError> {
    let action = match name {
        "importMessage" => "import",
        "insertMessage" => "insert",
        _ => return Err(GmailCallError::InvalidArgument),
    };
    let mut query = Vec::new();
    for key in [
        "internalDateSource",
        "neverMarkSpam",
        "processForCalendar",
        "deleted",
    ] {
        if let Some(value) = args.get(key).filter(|v| !v.is_null()) {
            if action == "insert" && matches!(key, "neverMarkSpam" | "processForCalendar") {
                return Err(GmailCallError::InvalidArgument);
            }
            let text = if key == "internalDateSource" {
                match value.as_str() {
                    Some("dateHeader") => "dateHeader",
                    Some("receivedTime") => "receivedTime",
                    _ => return Err(GmailCallError::InvalidArgument),
                }
            } else {
                match value.as_bool() {
                    Some(true) => "true",
                    Some(false) => "false",
                    None => return Err(GmailCallError::InvalidArgument),
                }
            };
            query.push((key, text));
        }
    }
    let mut metadata = Map::new();
    if let Some(thread) = args.get("threadId").filter(|v| !v.is_null()) {
        metadata.insert(
            "threadId".into(),
            Value::String(
                valid_id(thread.as_str().ok_or(GmailCallError::InvalidArgument)?)?.into(),
            ),
        );
    }
    if let Some(labels) = args.get("labelIds").filter(|v| !v.is_null()) {
        let labels = labels.as_array().ok_or(GmailCallError::InvalidArgument)?;
        for label in labels {
            valid_id(label.as_str().ok_or(GmailCallError::InvalidArgument)?)?;
        }
        metadata.insert("labelIds".into(), Value::Array(labels.clone()));
    }
    let bytes = match (
        args.get("raw").filter(|v| !v.is_null()),
        args.get("filePath").filter(|v| !v.is_null()),
    ) {
        (Some(raw), None) => {
            let raw = raw.as_str().ok_or(GmailCallError::InvalidArgument)?;
            if raw.len() > MAX_BYTES.div_ceil(3) * 4 {
                return Err(GmailCallError::InvalidArgument);
            }
            URL_SAFE_NO_PAD
                .decode(raw)
                .or_else(|_| URL_SAFE.decode(raw))
                .map_err(|_| GmailCallError::InvalidArgument)?
        }
        (None, Some(file)) => reader.ok_or(GmailCallError::InvalidArgument)?.read(
            Path::new(file.as_str().ok_or(GmailCallError::InvalidArgument)?),
            MAX_BYTES,
        )?,
        _ => return Err(GmailCallError::InvalidArgument),
    };
    if bytes.len() > MAX_BYTES
        || !(bytes.windows(4).any(|w| w == b"\r\n\r\n") || bytes.windows(2).any(|w| w == b"\n\n"))
    {
        return Err(GmailCallError::InvalidArgument);
    }
    if bytes.len() <= JSON_LIMIT {
        metadata.insert("raw".into(), Value::String(URL_SAFE_NO_PAD.encode(&bytes)));
        let mut body = json!(metadata);
        body.sort_all_objects();
        return Ok(IngestPlan {
            action,
            query,
            upload: false,
            content_type: "application/json".into(),
            body: body.to_string().into_bytes(),
            metadata: None,
        });
    }
    query.push(("uploadType", "resumable"));
    Ok(IngestPlan {
        action,
        query,
        upload: true,
        content_type: "message/rfc822".into(),
        body: bytes,
        metadata: Some(Value::Object(metadata)),
    })
}

/// Execute an ingest operation with an optional explicitly authorized file reader.
pub async fn execute_ingest_mutation(
    name: &str,
    ctx: &GmailCallContext,
    args: &Map<String, Value>,
    reader: Option<&dyn ConfinedReader>,
) -> Result<Value, GmailCallError> {
    let plan = plan_ingest_mutation(name, args, reader)?;
    let mut path = GmailPath::new("messages")?.segment(plan.action)?;
    if plan.upload {
        path = path.upload();
    }
    for (key, value) in plan.query {
        path = path.query(key, value);
    }
    if plan.upload {
        ctx.upload_resumable(
            &path,
            plan.metadata.ok_or(GmailCallError::InvalidArgument)?,
            plan.body,
        )
        .await
    } else {
        let body =
            serde_json::from_slice(&plan.body).map_err(|_| GmailCallError::InvalidArgument)?;
        ctx.mutate_json(Method::POST, &path, Some(body)).await
    }
}

struct IngestResolver {
    name: &'static str,
    ctx: Arc<GmailCallContext>,
    reader: Option<Arc<dyn ConfinedReader>>,
}
impl Resolver for IngestResolver {
    fn resolve(&self, args: Map<String, Value>) -> ResolverFuture<'_> {
        Box::pin(async move {
            execute_ingest_mutation(self.name, &self.ctx, &args, self.reader.as_deref())
                .await
                .map_err(|error| ResolverError {
                    message: error.to_string(),
                    published: true,
                })
        })
    }
}
/// Register operations without local file access.
pub fn register_ingest_resolvers(resolvers: &mut ResolverMap, ctx: Arc<GmailCallContext>) {
    register_ingest_resolvers_with_reader(resolvers, ctx, None);
}
/// Register operations with an explicitly authorized reader.
pub fn register_ingest_resolvers_with_reader(
    resolvers: &mut ResolverMap,
    ctx: Arc<GmailCallContext>,
    reader: Option<Arc<dyn ConfinedReader>>,
) {
    for name in ["importMessage", "insertMessage"] {
        resolvers.insert(
            (OperationKind::Mutation, name.into()),
            Arc::new(IngestResolver {
                name,
                ctx: Arc::clone(&ctx),
                reader: reader.clone(),
            }),
        );
    }
}

#[cfg(test)]
mod json_order_tests {
    use super::*;
    #[test]
    fn ingest_plan_sorts_wire_bytes() {
        let args = json!({"threadId":"thread", "labelIds":["label"], "raw":"WAoK"});
        let plan = plan_ingest_mutation("insertMessage", args.as_object().unwrap(), None).unwrap();
        assert_eq!(
            plan.body,
            br#"{"labelIds":["label"],"raw":"WAoK","threadId":"thread"}"#
        );
    }
}
