#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

mod service_state;

pub use service_state::{ServiceState, ServiceStateError, get_service_state};

/// Provider failure category for API Keys operations.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ApiKeysFailure {
    RateLimited,
    ProviderError,
    ClientError,
}

/// Classify a failed API Keys response without masking rate limits or server failures.
#[must_use]
pub fn classify_api_keys_failure(status: u16, provider_status: Option<&str>) -> ApiKeysFailure {
    if status == 429 || provider_status == Some("RESOURCE_EXHAUSTED") {
        ApiKeysFailure::RateLimited
    } else if (500..600).contains(&status) {
        ApiKeysFailure::ProviderError
    } else {
        ApiKeysFailure::ClientError
    }
}

/// Construct the canonical Resource Manager IAM permissions endpoint.
///
/// Returns `None` for an invalid project resource name.
#[must_use]
pub fn iam_permissions_path(project: &str) -> Option<String> {
    let id = project.strip_prefix("projects/")?;
    if id.is_empty()
        || !id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
    {
        return None;
    }
    Some(format!("/v3/{project}:testIamPermissions"))
}

/// Read-only operations supported by the reader tier.
pub enum ReadOperation<'a> {
    ServicesList {
        project: &'a str,
    },
    ServiceGet {
        project: &'a str,
        service: &'a str,
    },
    OperationGet {
        operation: &'a str,
    },
    IamPermissions {
        project: &'a str,
        permissions: Vec<String>,
    },
    ApiKeysList {
        project: &'a str,
    },
    ApiKeyGet {
        project: &'a str,
        key: &'a str,
    },
    BillingAccountsList,
    BillingAccountGet {
        account: &'a str,
    },
    BillingProjectGet {
        project: &'a str,
    },
    QuotaMetrics {
        project: &'a str,
        service: &'a str,
    },
    QuotaOverrides {
        project: &'a str,
        service: &'a str,
        metric: &'a str,
        limit: &'a str,
    },
}

#[derive(Debug, thiserror::Error)]
pub enum RequestError {
    #[error("invalid resource identifier or credential")]
    InvalidInput,
    #[error("unable to build request")]
    Build,
}

fn valid(value: &str) -> bool {
    !value.is_empty()
        && value != "."
        && value != ".."
        && value
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_' | b'.'))
}

/// Build a read operation using a fixed Google API origin.
pub fn build_request(
    op: ReadOperation<'_>,
    token: &str,
) -> Result<http::Request<bytes::Bytes>, RequestError> {
    if token.is_empty() {
        return Err(RequestError::InvalidInput);
    }
    let (url, body) = match op {
        ReadOperation::ServicesList { project } if valid(project) => (
            format!("https://serviceusage.googleapis.com/v1/projects/{project}/services"),
            None,
        ),
        ReadOperation::ServiceGet { project, service } if valid(project) && valid(service) => (
            format!("https://serviceusage.googleapis.com/v1/projects/{project}/services/{service}"),
            None,
        ),
        ReadOperation::OperationGet { operation } if valid(operation) => (
            format!("https://serviceusage.googleapis.com/v1/operations/{operation}"),
            None,
        ),
        ReadOperation::IamPermissions {
            project,
            permissions,
        } if valid(project) && !permissions.is_empty() => (
            format!(
                "https://cloudresourcemanager.googleapis.com/v3/projects/{project}:testIamPermissions"
            ),
            Some(serde_json::json!({"permissions":permissions})),
        ),
        ReadOperation::ApiKeysList { project } if valid(project) => (
            format!("https://apikeys.googleapis.com/v2/projects/{project}/locations/global/keys"),
            None,
        ),
        ReadOperation::ApiKeyGet { project, key } if valid(project) && valid(key) => (
            format!(
                "https://apikeys.googleapis.com/v2/projects/{project}/locations/global/keys/{key}"
            ),
            None,
        ),
        ReadOperation::BillingAccountsList => (
            "https://cloudbilling.googleapis.com/v1/billingAccounts".to_owned(),
            None,
        ),
        ReadOperation::BillingAccountGet { account } if valid(account) => (
            format!("https://cloudbilling.googleapis.com/v1/billingAccounts/{account}"),
            None,
        ),
        ReadOperation::BillingProjectGet { project } if valid(project) => (
            format!("https://cloudbilling.googleapis.com/v1/projects/{project}/billingInfo"),
            None,
        ),
        ReadOperation::QuotaMetrics { project, service } if valid(project) && valid(service) => (
            format!(
                "https://serviceusage.googleapis.com/v1beta1/projects/{project}/services/{service}/consumerQuotaMetrics"
            ),
            None,
        ),
        ReadOperation::QuotaOverrides {
            project,
            service,
            metric,
            limit,
        } if valid(project)
            && valid(service)
            && !metric.is_empty()
            && !limit.is_empty()
            && !matches!(metric, "." | "..")
            && !matches!(limit, "." | "..") =>
        {
            let mut url = url::Url::parse("https://serviceusage.googleapis.com")
                .map_err(|_| RequestError::Build)?;
            url.path_segments_mut()
                .map_err(|_| RequestError::Build)?
                .clear()
                .extend([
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
            (url.into(), None)
        }
        _ => return Err(RequestError::InvalidInput),
    };
    let bearer = zeroize::Zeroizing::new(format!("Bearer {token}"));
    let mut authorization =
        http::HeaderValue::from_str(&bearer).map_err(|_| RequestError::Build)?;
    authorization.set_sensitive(true);
    let mut builder = http::Request::builder()
        .method(if body.is_some() {
            http::Method::POST
        } else {
            http::Method::GET
        })
        .uri(url)
        .header(http::header::AUTHORIZATION, authorization);
    let payload = if let Some(body) = body {
        builder = builder.header(http::header::CONTENT_TYPE, "application/json");
        serde_json::to_vec(&body).map_err(|_| RequestError::Build)?
    } else {
        Vec::new()
    };
    builder
        .body(bytes::Bytes::from(payload))
        .map_err(|_| RequestError::Build)
}

#[cfg(test)]
mod tests {
    use super::{ApiKeysFailure, classify_api_keys_failure, iam_permissions_path};

    #[test]
    fn api_keys_failure_preserves_rate_limit_and_server_error() {
        assert_eq!(
            classify_api_keys_failure(429, None),
            ApiKeysFailure::RateLimited
        );
        assert_eq!(
            classify_api_keys_failure(403, Some("RESOURCE_EXHAUSTED")),
            ApiKeysFailure::RateLimited
        );
        assert_eq!(
            classify_api_keys_failure(503, None),
            ApiKeysFailure::ProviderError
        );
        assert_eq!(
            classify_api_keys_failure(400, None),
            ApiKeysFailure::ClientError
        );
    }

    #[test]
    fn iam_permissions_uses_canonical_project_path() {
        assert_eq!(
            iam_permissions_path("projects/example-project"),
            Some("/v3/projects/example-project:testIamPermissions".to_owned())
        );
        assert_eq!(iam_permissions_path("projects/example/other"), None);
        assert_eq!(iam_permissions_path("projects/"), None);
    }

    #[test]
    fn iam_request_uses_post_and_canonical_endpoint() {
        let req = super::build_request(
            super::ReadOperation::IamPermissions {
                project: "p1",
                permissions: vec!["resourcemanager.projects.get".to_owned()],
            },
            "token",
        )
        .unwrap();
        assert_eq!(req.method(), http::Method::POST);
        assert_eq!(req.uri().path(), "/v3/projects/p1:testIamPermissions");
    }

    #[test]
    fn quota_override_list_encodes_resource_segments() {
        let req = super::build_request(
            super::ReadOperation::QuotaOverrides {
                project: "123",
                service: "compute.googleapis.com",
                metric: "compute.googleapis.com/cpus",
                limit: "/project/region",
            },
            "token",
        )
        .unwrap();
        assert_eq!(req.method(), http::Method::GET);
        assert_eq!(
            req.uri().path(),
            "/v1beta1/projects/123/services/compute.googleapis.com/consumerQuotaMetrics/compute.googleapis.com%2Fcpus/limits/%2Fproject%2Fregion/consumerOverrides"
        );
    }
}
