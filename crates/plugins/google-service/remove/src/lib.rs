#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use bytes::Bytes;
use http::{Method, Request};

/// Destructive operations available to the deleter tier.
pub enum RemoveOperation<'a> {
    ProjectDelete {
        project: &'a str,
    },
    ProjectUndelete {
        project: &'a str,
    },
    ApiKeyDelete {
        project: &'a str,
        key: &'a str,
    },
    ApiKeyUndelete {
        project: &'a str,
        key: &'a str,
    },
    QuotaOverride {
        project: &'a str,
        service: &'a str,
        metric: &'a str,
        limit: &'a str,
        override_id: &'a str,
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

/// Build one delete or undelete request against a fixed provider origin.
pub fn build_request(op: RemoveOperation<'_>, token: &str) -> Result<Request<Bytes>, RequestError> {
    if token.is_empty() {
        return Err(RequestError::InvalidInput);
    }
    let (method, url) = match op {
        RemoveOperation::ProjectDelete { project }
        | RemoveOperation::ProjectUndelete { project } => {
            if !valid(project) {
                return Err(RequestError::InvalidInput);
            }
            let undelete = matches!(op, RemoveOperation::ProjectUndelete { .. });
            (
                if undelete {
                    Method::POST
                } else {
                    Method::DELETE
                },
                format!(
                    "https://cloudresourcemanager.googleapis.com/v3/projects/{project}{}",
                    if undelete { ":undelete" } else { "" }
                ),
            )
        }
        RemoveOperation::ApiKeyDelete { project, key }
        | RemoveOperation::ApiKeyUndelete { project, key } => {
            if !valid(project) || !valid(key) {
                return Err(RequestError::InvalidInput);
            }
            let undelete = matches!(op, RemoveOperation::ApiKeyUndelete { .. });
            (
                if undelete {
                    Method::POST
                } else {
                    Method::DELETE
                },
                format!(
                    "https://apikeys.googleapis.com/v2/projects/{project}/locations/global/keys/{key}{}",
                    if undelete { ":undelete" } else { "" }
                ),
            )
        }
        RemoveOperation::QuotaOverride {
            project,
            service,
            metric,
            limit,
            override_id,
        } => {
            if !valid(project)
                || !valid(service)
                || !valid(override_id)
                || metric.is_empty()
                || limit.is_empty()
                || matches!(metric, "." | "..")
                || matches!(limit, "." | "..")
            {
                return Err(RequestError::InvalidInput);
            }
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
                    override_id,
                ]);
            (Method::DELETE, url.into())
        }
    };
    Request::builder()
        .method(method)
        .uri(url)
        .header(http::header::AUTHORIZATION, format!("Bearer {token}"))
        .body(Bytes::new())
        .map_err(|_| RequestError::Build)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn project_undelete_is_a_post_and_unsafe_paths_are_rejected() {
        let req =
            build_request(RemoveOperation::ProjectUndelete { project: "p1" }, "token").unwrap();
        assert_eq!(req.method(), Method::POST);
        assert_eq!(req.uri().path(), "/v3/projects/p1:undelete");
        assert!(
            build_request(
                RemoveOperation::ProjectDelete { project: "../bad" },
                "token"
            )
            .is_err()
        );
    }
    #[test]
    fn quota_delete_encodes_metric_and_limit() {
        let req = build_request(
            RemoveOperation::QuotaOverride {
                project: "123",
                service: "compute.googleapis.com",
                metric: "compute.googleapis.com/cpus",
                limit: "/project/region",
                override_id: "a1",
            },
            "token",
        )
        .unwrap();
        assert_eq!(req.method(), Method::DELETE);
        assert_eq!(
            req.uri().path(),
            "/v1beta1/projects/123/services/compute.googleapis.com/consumerQuotaMetrics/compute.googleapis.com%2Fcpus/limits/%2Fproject%2Fregion/consumerOverrides/a1"
        );
    }
}
