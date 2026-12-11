#![forbid(unsafe_code)]
//! Google Analytics writer mutation metadata and resolvers.
pub mod capabilities;
mod resources;
use bytes::Bytes;
use capabilities::{MUTATIONS, MutationSpec};
use http::{
    Request,
    header::{AUTHORIZATION, CONTENT_TYPE, HeaderValue},
};
use noko_httpx::{HttpDoer, HttpxClient, Outcome, read_body};
use noko_plugin_ganalytics_core::{
    failure::{ResponseCompletion, analytics_map_failure},
    secret::SecretValue,
};
use noko_tool_kit::{
    catalog::{ArgDef, Catalog, Operation, OperationKind, TypeRef},
    graphql::{Resolver, ResolverFuture, ResolverMap, runtime::ResolverError},
};
use serde_json::{Map, Value};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

/// Extend the reader catalog with all writer mutation definitions.
#[must_use]
pub fn writer_catalog() -> Catalog {
    let mut catalog = noko_plugin_ganalytics_read::catalog::account_catalog();
    catalog.tier = "writer".into();
    for spec in MUTATIONS.iter() {
        let mut args: Vec<_> = spec
            .required_args
            .iter()
            .map(|name| ArgDef {
                name: (*name).into(),
                description: None,
                ty: TypeRef::NonNull(Box::new(TypeRef::Named(
                    if Some(*name) == spec.body_arg {
                        "JSON"
                    } else {
                        "String"
                    }
                    .into(),
                ))),
                default_value: None,
            })
            .collect();
        for param in spec.query_params {
            use capabilities::QueryKind;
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
        catalog.operations.push(Operation {
            name: spec.field.into(),
            kind: OperationKind::Mutation,
            description: None,
            args,
            result_type: Some(TypeRef::Named("JSON".into())),
        });
    }
    catalog
}

/// Build a fixed-host request, rejecting invalid names before transport.
pub fn mutation_request(
    spec: &MutationSpec,
    args: &Map<String, Value>,
    token: &SecretValue,
) -> Result<Request<Bytes>, &'static str> {
    if !spec.supported {
        return Err("mutation is unsupported");
    }
    for key in spec.required_args {
        if !args.contains_key(*key) || args[*key].is_null() {
            return Err("required mutation argument is missing");
        }
    }
    let mut path = spec.path_template.to_owned();
    for key in ["name", "parent"] {
        if path.contains(&format!("{{{key}}}")) {
            let value = args
                .get(key)
                .and_then(Value::as_str)
                .ok_or("resource name is required")?;
            if spec.http_method != "DELETE" && !resources::valid(spec.field, value) {
                return Err("invalid resource name");
            }
            path = path.replace(&format!("{{{key}}}"), value);
        }
    }
    let mut url = url::Url::parse(&format!(
        "https://{}{}{}{}",
        spec.service.host(),
        spec.service.path_prefix(),
        if path.is_empty() { "" } else { "/" },
        path
    ))
    .map_err(|_| "invalid mutation endpoint")?;
    if !spec.service.permits_url(&url) {
        return Err("invalid mutation endpoint");
    }
    if let Some(key) = spec.update_mask_arg {
        let mask = args
            .get(key)
            .and_then(Value::as_str)
            .ok_or("update mask is required")?;
        url.query_pairs_mut().append_pair("updateMask", mask);
    }
    for param in spec.query_params {
        use capabilities::QueryKind;
        let Some(value) = args.get(param.name).filter(|v| !v.is_null()) else {
            if param.required {
                return Err("required query argument is missing");
            }
            continue;
        };
        let values: Vec<String> = match param.kind {
            QueryKind::String => vec![
                value
                    .as_str()
                    .filter(|s| !s.is_empty() && !s.chars().any(char::is_control))
                    .ok_or("invalid query argument")?
                    .to_owned(),
            ],
            QueryKind::Boolean => {
                vec![value.as_bool().ok_or("invalid query argument")?.to_string()]
            }
            QueryKind::Strings => {
                let list = value
                    .as_array()
                    .filter(|v| !v.is_empty())
                    .ok_or("invalid query argument")?;
                list.iter()
                    .map(|v| {
                        v.as_str()
                            .filter(|s| {
                                !s.is_empty()
                                    && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
                            })
                            .map(str::to_owned)
                            .ok_or("invalid query argument")
                    })
                    .collect::<Result<_, _>>()?
            }
        };
        for value in values {
            if param.name == "settingSource"
                && !["settingSourceUnspecified", "current", "other"].contains(&value.as_str())
            {
                return Err("invalid query argument");
            }
            url.query_pairs_mut().append_pair(param.name, &value);
        }
    }
    let body = match spec.body_arg {
        Some(key) => {
            let mut value = args.get(key).ok_or("mutation body is required")?.clone();
            value.sort_all_objects();
            serde_json::to_vec(&value).map_err(|_| "invalid mutation body")?
        }
        None => Vec::new(),
    };
    let mut auth = HeaderValue::from_str(&format!("Bearer {}", token.expose()))
        .map_err(|_| "invalid access token")?;
    auth.set_sensitive(true);
    Request::builder()
        .method(spec.http_method)
        .uri(url.as_str())
        .header(AUTHORIZATION, auth)
        .header(CONTENT_TYPE, "application/json")
        .body(Bytes::from(body))
        .map_err(|_| "invalid mutation request")
}

/// Send a mutation exactly once and classify uncertain outcomes.
pub async fn dispatch_mutation(
    client: &HttpxClient,
    request: Request<Bytes>,
    cancel: &CancellationToken,
) -> Result<Value, &'static str> {
    let response = match client.execute(request, cancel).await {
        Ok(response) => response,
        Err(error) => {
            let outcome = match error {
                noko_httpx::HttpxError::Transport { failure, .. } => failure.outcome(),
                _ => Outcome::Unknown,
            };
            let classification = analytics_map_failure(
                false,
                true,
                outcome,
                None,
                ResponseCompletion::IncompleteBodyIo,
            );
            return Err(if classification.outcome_unknown {
                "mutation outcome unknown; verify state before retrying"
            } else {
                "mutation request failed"
            });
        }
    };
    let status = response.status();
    let body = read_body(response, 8 * 1024 * 1024).await;
    let completion = if body.is_ok() {
        ResponseCompletion::Complete
    } else {
        ResponseCompletion::IncompleteBodyIo
    };
    if !status.is_success() || body.is_err() {
        let classification = analytics_map_failure(
            false,
            true,
            Outcome::Unknown,
            Some(status.as_u16()),
            completion,
        );
        return Err(if classification.outcome_unknown {
            "mutation outcome unknown; verify state before retrying"
        } else {
            "mutation request rejected"
        });
    }
    let body = body.map_err(|_| "mutation outcome unknown; verify state before retrying")?;
    if body.is_empty() {
        return Ok(Value::Null);
    }
    serde_json::from_slice(&body).map_err(|_| "mutation response was invalid JSON")
}

struct MutationResolver {
    spec: &'static MutationSpec,
    token: SecretValue,
    cancel: CancellationToken,
}
impl Resolver for MutationResolver {
    fn resolve(&self, arguments: Map<String, Value>) -> ResolverFuture<'_> {
        Box::pin(async move {
            let request =
                mutation_request(self.spec, &arguments, &self.token).map_err(published)?;
            let client = noko_plugin_ganalytics_core::refuse_redirects_client();
            dispatch_mutation(&client, request, &self.cancel)
                .await
                .map_err(published)
        })
    }
}
fn published(message: &'static str) -> ResolverError {
    ResolverError {
        message: message.into(),
        published: true,
    }
}

/// Register all writer mutations, including fail-closed unsupported entries.
pub fn register_writer_resolvers(
    resolvers: &mut ResolverMap,
    token: SecretValue,
    cancel: CancellationToken,
) {
    for spec in MUTATIONS.iter() {
        resolvers.insert(
            (OperationKind::Mutation, spec.field.into()),
            Arc::new(MutationResolver {
                spec,
                token: token.clone(),
                cancel: cancel.clone(),
            }),
        );
    }
}

#[cfg(test)]
mod json_order_tests {
    use super::*;
    #[test]
    fn mutation_request_sorts_nested_wire_bytes() {
        let spec = MUTATIONS
            .iter()
            .find(|s| s.field == "gaCreateAudience")
            .unwrap();
        let args =
            serde_json::json!({"parent":"properties/123", "body":{"z":[{"z":1,"a":2}],"a":3}});
        let token = SecretValue::new("synthetic-token".into());
        let request = mutation_request(spec, args.as_object().unwrap(), &token).unwrap();
        assert_eq!(request.body().as_ref(), br#"{"a":3,"z":[{"a":2,"z":1}]}"#);
    }
}
