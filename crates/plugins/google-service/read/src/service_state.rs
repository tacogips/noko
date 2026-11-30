//! Bounded single-attempt reads of Service Usage enabled state.

use bytes::Bytes;
use http::{Request, StatusCode};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body};
use serde::Deserialize;
use tokio_util::sync::CancellationToken;

use crate::{ReadOperation, RequestError, build_request};

/// Whether a Google API is enabled on the requested Cloud project.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum ServiceState {
    Disabled,
    Enabled,
}

/// Service Usage state lookup failure.
#[derive(Debug, thiserror::Error)]
pub enum ServiceStateError {
    #[error(transparent)]
    Request(#[from] RequestError),
    #[error("Service Usage request failed")]
    Transport,
    #[error("Service Usage returned HTTP {0}")]
    Provider(StatusCode),
    #[error("invalid Service Usage response")]
    Response,
}

#[derive(Deserialize)]
struct Service {
    state: ServiceState,
}

/// Get only the enabled state of a Google API on a Cloud project.
///
/// Sends one bounded read to Service Usage and refuses redirects.
pub async fn get_service_state(
    project: &str,
    service: &str,
    token: &str,
    cancel: &CancellationToken,
) -> Result<ServiceState, ServiceStateError> {
    let request = state_request(project, service, token)?;
    execute(request, cancel).await
}

fn state_request(
    project: &str,
    service: &str,
    token: &str,
) -> Result<Request<Bytes>, RequestError> {
    let mut request = build_request(ReadOperation::ServiceGet { project, service }, token)?;
    let mut parts = request.uri().clone().into_parts();
    parts.path_and_query = Some(
        format!("{}?fields=state", request.uri().path())
            .parse()
            .map_err(|_| RequestError::Build)?,
    );
    *request.uri_mut() = http::Uri::from_parts(parts).map_err(|_| RequestError::Build)?;
    Ok(request)
}

async fn execute(
    request: Request<Bytes>,
    cancel: &CancellationToken,
) -> Result<ServiceState, ServiceStateError> {
    let client = HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::RefuseRedirects,
        ..ClientOptions::default()
    });
    let response = client
        .execute(request, cancel)
        .await
        .map_err(|_| ServiceStateError::Transport)?;
    if !response.status().is_success() {
        return Err(ServiceStateError::Provider(response.status()));
    }
    let bytes = read_body(response, 16 * 1024)
        .await
        .map_err(|_| ServiceStateError::Response)?;
    let service: Service =
        serde_json::from_slice(&bytes).map_err(|_| ServiceStateError::Response)?;
    Ok(service.state)
}

#[cfg(test)]
mod tests;
