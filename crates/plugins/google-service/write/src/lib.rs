#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use bytes::Bytes;
use http::{Method, Request};

/// Write operations available to the writer tier.
pub enum WriteOperation<'a> {
    ProjectCreate {
        body: serde_json::Value,
        billing_account: Option<&'a str>,
    },
    ServiceEnable {
        project: &'a str,
        service: &'a str,
    },
    ServiceDisable {
        project: &'a str,
        service: &'a str,
    },
    ServicesBatchEnable {
        project: &'a str,
        services: Vec<String>,
    },
    ApiKeyCreate {
        project: &'a str,
        body: serde_json::Value,
    },
    ApiKeyRestrict {
        project: &'a str,
        key: &'a str,
        body: serde_json::Value,
    },
    ApiKeyString {
        project: &'a str,
        key: &'a str,
    },
    QuotaOverride {
        project: &'a str,
        service: &'a str,
        metric: &'a str,
        limit: &'a str,
        override_id: Option<&'a str>,
        value: i64,
    },
}

#[derive(Debug, thiserror::Error)]
pub enum RequestError {
    #[error("billing account must be configured with noko-google-service-admin")]
    BillingRequiresAdmin,
    #[error("invalid resource identifier or credential")]
    InvalidInput,
    #[error("unable to build request")]
    Build,
}

fn valid(value: &str) -> bool {
    !value.is_empty()
        && value
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_' | b'.'))
        && value != "."
        && value != ".."
}

/// Build one request to a fixed Google API origin; callers must dispatch it at most once.
pub fn build_request(op: WriteOperation<'_>, token: &str) -> Result<Request<Bytes>, RequestError> {
    if token.is_empty() {
        return Err(RequestError::InvalidInput);
    }
    let (method, url, body) = match op {
        WriteOperation::ProjectCreate {
            body,
            billing_account,
        } => {
            if billing_account.is_some() {
                return Err(RequestError::BillingRequiresAdmin);
            }
            (
                Method::POST,
                "https://cloudresourcemanager.googleapis.com/v3/projects".to_owned(),
                Some(body),
            )
        }
        WriteOperation::ServiceEnable { project, service }
        | WriteOperation::ServiceDisable { project, service } => {
            if !valid(project) || !valid(service) {
                return Err(RequestError::InvalidInput);
            }
            let action = if matches!(op, WriteOperation::ServiceEnable { .. }) {
                "enable"
            } else {
                "disable"
            };
            (
                Method::POST,
                format!(
                    "https://serviceusage.googleapis.com/v1/projects/{project}/services/{service}:{action}"
                ),
                Some(serde_json::json!({})),
            )
        }
        WriteOperation::ServicesBatchEnable { project, services } => {
            if !valid(project) || services.is_empty() || services.iter().any(|v| !valid(v)) {
                return Err(RequestError::InvalidInput);
            }
            (
                Method::POST,
                format!(
                    "https://serviceusage.googleapis.com/v1/projects/{project}/services:batchEnable"
                ),
                Some(serde_json::json!({"serviceIds": services})),
            )
        }
        WriteOperation::ApiKeyCreate { project, body } => {
            if !valid(project) {
                return Err(RequestError::InvalidInput);
            }
            (
                Method::POST,
                format!(
                    "https://apikeys.googleapis.com/v2/projects/{project}/locations/global/keys"
                ),
                Some(body),
            )
        }
        WriteOperation::ApiKeyRestrict { project, key, body } => {
            if !valid(project) || !valid(key) {
                return Err(RequestError::InvalidInput);
            }
            (
                Method::PATCH,
                format!(
                    "https://apikeys.googleapis.com/v2/projects/{project}/locations/global/keys/{key}"
                ),
                Some(body),
            )
        }
        WriteOperation::ApiKeyString { project, key } => {
            if !valid(project) || !valid(key) {
                return Err(RequestError::InvalidInput);
            }
            (
                Method::GET,
                format!(
                    "https://apikeys.googleapis.com/v2/projects/{project}/locations/global/keys/{key}/keyString"
                ),
                None,
            )
        }
        WriteOperation::QuotaOverride {
            project,
            service,
            metric,
            limit,
            override_id,
            value,
        } => {
            if !valid(project)
                || !valid(service)
                || metric.is_empty()
                || limit.is_empty()
                || matches!(metric, "." | "..")
                || matches!(limit, "." | "..")
                || override_id.is_some_and(|id| !valid(id))
                || value < -1
            {
                return Err(RequestError::InvalidInput);
            }
            let mut url = url::Url::parse("https://serviceusage.googleapis.com")
                .map_err(|_| RequestError::Build)?;
            {
                let mut segments = url.path_segments_mut().map_err(|_| RequestError::Build)?;
                segments.clear().extend([
                    "v1beta1",
                    "projects",
                    project,
                    "services",
                    service,
                    "consumerQuotaMetrics",
                    metric,
                    "limits",
                    limit,
                    "consumerOverrides",
                ]);
                if let Some(id) = override_id {
                    segments.push(id);
                }
            }
            if override_id.is_some() {
                url.query_pairs_mut()
                    .append_pair("updateMask", "overrideValue");
            }
            (
                if override_id.is_some() {
                    Method::PATCH
                } else {
                    Method::POST
                },
                url.into(),
                Some(serde_json::json!({"overrideValue": value.to_string()})),
            )
        }
    };
    let mut builder = Request::builder()
        .method(method)
        .uri(url)
        .header(http::header::AUTHORIZATION, format!("Bearer {token}"));
    let bytes = if let Some(mut value) = body {
        builder = builder.header(http::header::CONTENT_TYPE, "application/json");
        value.sort_all_objects();
        serde_json::to_vec(&value).map_err(|_| RequestError::Build)?
    } else {
        Vec::new()
    };
    builder
        .body(Bytes::from(bytes))
        .map_err(|_| RequestError::Build)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn writer_rejects_billing_and_invalid_paths() {
        let result = build_request(
            WriteOperation::ProjectCreate {
                body: serde_json::json!({}),
                billing_account: Some("x"),
            },
            "token",
        );
        assert!(matches!(result, Err(RequestError::BillingRequiresAdmin)));
        assert!(
            build_request(
                WriteOperation::ServiceEnable {
                    project: "../bad",
                    service: "serviceusage.googleapis.com"
                },
                "token"
            )
            .is_err()
        );
    }
    #[test]
    fn writer_builds_single_enable_request() {
        let req = build_request(
            WriteOperation::ServiceEnable {
                project: "p1",
                service: "serviceusage.googleapis.com",
            },
            "token",
        )
        .unwrap();
        assert_eq!(req.method(), Method::POST);
        assert_eq!(
            req.uri().path(),
            "/v1/projects/p1/services/serviceusage.googleapis.com:enable"
        );
    }

    #[test]
    fn quota_override_encodes_metric_and_limit_and_rejects_invalid_values() {
        let make = |value| WriteOperation::QuotaOverride {
            project: "123",
            service: "compute.googleapis.com",
            metric: "compute.googleapis.com/cpus",
            limit: "/project/region",
            override_id: None,
            value,
        };
        let request = build_request(make(-1), "token").unwrap();
        assert_eq!(request.method(), Method::POST);
        assert_eq!(
            request.uri().path(),
            "/v1beta1/projects/123/services/compute.googleapis.com/consumerQuotaMetrics/compute.googleapis.com%2Fcpus/limits/%2Fproject%2Fregion/consumerOverrides"
        );
        assert!(build_request(make(-2), "token").is_err());
    }
}

#[cfg(test)]
mod json_order_tests {
    use super::*;
    #[test]
    fn service_request_sorts_nested_wire_bytes() {
        let body = serde_json::json!({"z":[{"z":1,"a":2}],"a":3});
        let request = build_request(
            WriteOperation::ProjectCreate {
                body,
                billing_account: None,
            },
            "synthetic",
        )
        .unwrap();
        assert_eq!(request.body().as_ref(), br#"{"a":3,"z":[{"a":2,"z":1}]}"#);
    }
}
