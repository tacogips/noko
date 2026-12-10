#![forbid(unsafe_code)]
//! Administrative operations for Google Analytics and Tag Manager.
mod metadata;

use bytes::Bytes;
use http::{
    Request,
    header::{AUTHORIZATION, HeaderValue},
};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body};
use noko_plugin_ganalytics_core::{resources::matches_resource_pattern, secret::SecretValue};
use noko_plugin_ganalytics_write::{
    capabilities::MutationSpec, dispatch_mutation, mutation_request,
};
use noko_tool_kit::{
    catalog::{ArgDef, Catalog, Operation, OperationKind, TypeRef},
    graphql::{Resolver, ResolverFuture, ResolverMap, runtime::ResolverError},
};
use serde_json::{Map, Value};
use std::{sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

pub use metadata::{QuerySpec, admin_mutations, admin_queries};

/// Require a verbatim confirmation of the target before deletion.
pub fn confirm_delete(target: &str, confirmation: &str) -> Result<(), &'static str> {
    if !target.is_empty() && confirmation == target {
        Ok(())
    } else {
        Err("Confirmation must exactly match the target resource.")
    }
}

/// Extend the writer catalog with the administrative operations.
#[must_use]
pub fn admin_catalog() -> Catalog {
    let mut catalog = noko_plugin_ganalytics_write::writer_catalog();
    catalog.tier = "admin".into();
    for spec in admin_mutations() {
        let mut args: Vec<_> = spec
            .required_args
            .iter()
            .map(|name| {
                arg(
                    name,
                    if Some(*name) == spec.body_arg {
                        "JSON"
                    } else {
                        "String"
                    },
                )
            })
            .collect();
        for param in spec.query_params {
            use noko_plugin_ganalytics_write::capabilities::QueryKind;
            let ty = match param.kind {
                QueryKind::String => TypeRef::Named("String".into()),
                QueryKind::Boolean => TypeRef::Named("Boolean".into()),
                QueryKind::Strings => TypeRef::List(Box::new(TypeRef::NonNull(Box::new(
                    TypeRef::Named("String".into()),
                )))),
            };
            args.push(ArgDef {
                name: param.name.into(),
                description: None,
                ty: if param.required {
                    TypeRef::NonNull(Box::new(ty))
                } else {
                    ty
                },
                default_value: None,
            });
        }
        if spec.field.contains("Delete") {
            args.push(arg("confirm", "String"));
        }
        catalog.operations.push(Operation {
            name: spec.field.into(),
            kind: OperationKind::Mutation,
            description: None,
            args,
            result_type: Some(TypeRef::Named("JSON".into())),
        });
    }
    for spec in admin_queries() {
        catalog.operations.push(Operation {
            name: spec.field.into(),
            kind: OperationKind::Query,
            description: None,
            args: vec![arg(spec.argument, "String")],
            result_type: Some(TypeRef::Named("JSON".into())),
        });
    }
    catalog
}
fn arg(name: &str, kind: &str) -> ArgDef {
    ArgDef {
        name: name.into(),
        description: None,
        ty: TypeRef::NonNull(Box::new(TypeRef::Named(kind.into()))),
        default_value: None,
    }
}

/// Build a mutation after verifying deletion confirmation locally.
pub fn admin_mutation_request(
    spec: &MutationSpec,
    args: &Map<String, Value>,
    token: &SecretValue,
) -> Result<Request<Bytes>, &'static str> {
    if spec.field.contains("Delete") {
        let target = args
            .get("name")
            .or_else(|| args.get("parent"))
            .and_then(Value::as_str)
            .ok_or("delete target is required")?;
        let confirm = args
            .get("confirm")
            .and_then(Value::as_str)
            .ok_or("delete confirmation is required")?;
        confirm_delete(target, confirm)?;
    }
    if spec.http_method == "DELETE" && spec.supported {
        let name = args
            .get("name")
            .and_then(Value::as_str)
            .ok_or("delete target is required")?;
        let pattern = if let Some(pattern) = metadata::delete_pattern(spec.field) {
            pattern.to_owned()
        } else if let Some((parent, collection)) = metadata::delete_collection(spec.field) {
            format!("{parent}/{collection}/{{id}}")
        } else {
            return Err("mutation is unsupported");
        };
        if !matches_resource_pattern(name, &[&pattern]) {
            return Err("invalid delete target");
        }
    }
    mutation_request(spec, args, token)
}

/// Build an administrative query with a fixed service host.
pub fn admin_query_request(
    spec: &QuerySpec,
    args: &Map<String, Value>,
    token: &SecretValue,
) -> Result<Request<Bytes>, &'static str> {
    if !spec.supported {
        return Err("query is unsupported");
    }
    let resource = args
        .get(spec.argument)
        .and_then(Value::as_str)
        .ok_or("resource name is required")?;
    if !matches_resource_pattern(resource, &[spec.resource_pattern]) {
        return Err("invalid resource name");
    }
    let url = url::Url::parse(&format!(
        "https://{}{}/{}",
        spec.service.host(),
        spec.service.path_prefix(),
        spec.path.replace("{resource}", resource)
    ))
    .map_err(|_| "invalid query endpoint")?;
    if !spec.service.permits_url(&url) {
        return Err("invalid query endpoint");
    }
    let mut auth = HeaderValue::from_str(&format!("Bearer {}", token.expose()))
        .map_err(|_| "invalid access token")?;
    auth.set_sensitive(true);
    Request::get(url.as_str())
        .header(AUTHORIZATION, auth)
        .body(Bytes::new())
        .map_err(|_| "invalid query request")
}

struct AdminResolver {
    mutation: Option<&'static MutationSpec>,
    query: Option<&'static QuerySpec>,
    token: SecretValue,
    cancel: CancellationToken,
}
impl Resolver for AdminResolver {
    fn resolve(&self, args: Map<String, Value>) -> ResolverFuture<'_> {
        Box::pin(async move {
            let client = HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                timeout: Some(Duration::from_secs(30)),
                ..ClientOptions::default()
            });
            if let Some(spec) = self.mutation {
                let request =
                    admin_mutation_request(spec, &args, &self.token).map_err(published)?;
                return dispatch_mutation(&client, request, &self.cancel)
                    .await
                    .map_err(published);
            }
            let spec = self
                .query
                .ok_or_else(|| published("query is unsupported"))?;
            let request = admin_query_request(spec, &args, &self.token).map_err(published)?;
            dispatch_query(&client, request, &self.cancel)
                .await
                .map_err(published)
        })
    }
}
/// Execute a prepared query and classify response errors.
pub async fn dispatch_query(
    client: &HttpxClient,
    request: Request<Bytes>,
    cancel: &CancellationToken,
) -> Result<Value, &'static str> {
    let response = client
        .execute(request, cancel)
        .await
        .map_err(|_| "query request failed")?;
    if !response.status().is_success() {
        return Err("query request rejected");
    }
    let body = read_body(response, 8 * 1024 * 1024)
        .await
        .map_err(|_| "query response could not be read")?;
    serde_json::from_slice(&body).map_err(|_| "query response was invalid JSON")
}
fn published(message: &'static str) -> ResolverError {
    ResolverError {
        message: message.into(),
        published: true,
    }
}

/// Register all administrative resolvers, including unsupported operations.
pub fn register_admin_resolvers(
    resolvers: &mut ResolverMap,
    token: SecretValue,
    cancel: CancellationToken,
) {
    for spec in admin_mutations() {
        resolvers.insert(
            (OperationKind::Mutation, spec.field.into()),
            Arc::new(AdminResolver {
                mutation: Some(spec),
                query: None,
                token: token.clone(),
                cancel: cancel.clone(),
            }),
        );
    }
    for spec in admin_queries() {
        resolvers.insert(
            (OperationKind::Query, spec.field.into()),
            Arc::new(AdminResolver {
                mutation: None,
                query: Some(spec),
                token: token.clone(),
                cancel: cancel.clone(),
            }),
        );
    }
}
