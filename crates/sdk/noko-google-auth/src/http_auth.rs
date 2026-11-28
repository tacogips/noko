//! Buffered authenticated HTTP requests and bounded replay.
use crate::{SecretString, error::AuthError};
use bytes::Bytes;
use http::{Request, Response, header::AUTHORIZATION};
use noko_httpx::{
    ClientOptions, HttpDoer, HttpxClient, HttpxError, RedirectPolicy, RedirectRefusalReason, Stage,
    WriteRetryDecision,
};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;
/// Supplies a token and supports explicit refresh when credentials permit it.
pub trait TokenProvider: Send + Sync {
    fn token(&self, force_refresh: bool) -> BoxFuture<'_, Result<SecretString, AuthError>>;
    fn refreshable(&self) -> bool;
}
/// A fully buffered HTTP transport.
pub trait AuthHttpTransport: Send + Sync {
    fn execute<'a>(
        &'a self,
        request: Request<Bytes>,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<Response<Vec<u8>>, HttpxError>>;
}
/// Production HTTP adapter that refuses redirects and cancels body reads.
pub struct HttpxAuthTransport {
    client: HttpxClient,
    body_limit: u64,
}
impl HttpxAuthTransport {
    pub fn new(body_limit: u64) -> Self {
        Self {
            client: HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                ..ClientOptions::default()
            }),
            body_limit,
        }
    }
}
impl AuthHttpTransport for HttpxAuthTransport {
    fn execute<'a>(
        &'a self,
        request: Request<Bytes>,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<Response<Vec<u8>>, HttpxError>> {
        Box::pin(async move {
            if cancel.is_cancelled() {
                return Err(HttpxError::Cancelled);
            }
            let response = self.client.execute(request, cancel).await;
            if cancel.is_cancelled() {
                return Err(HttpxError::Cancelled);
            }
            let response = response?;
            if response.status().is_redirection() {
                return Err(HttpxError::RedirectRefused {
                    reason: RedirectRefusalReason::InvalidTarget,
                });
            }
            let status = response.status();
            let headers = response.headers().clone();
            let bytes = tokio::select! { biased; () = cancel.cancelled() => return Err(HttpxError::Cancelled), data = noko_httpx::read_body(response, self.body_limit) => data? };
            let mut result = Response::new(bytes);
            *result.status_mut() = status;
            *result.headers_mut() = headers;
            Ok(result)
        })
    }
}

/// A replayable request with explicitly chosen retry and authentication policy.
pub struct AuthRequest {
    pub request: Request<Bytes>,
    pub safe_method: bool,
    pub replayable_body: bool,
    pub allow_auth_replay: bool,
}
/// Applies bearer authentication and retry decisions to a buffered transport.
pub struct AuthMiddleware<T> {
    pub transport: T,
}
impl<T: AuthHttpTransport> AuthMiddleware<T> {
    pub async fn execute(
        &self,
        request: AuthRequest,
        provider: &dyn TokenProvider,
        cancel: &CancellationToken,
    ) -> Result<Response<Vec<u8>>, AuthError> {
        let mut token = provider.token(false).await?;
        let mut refreshed = false;
        let mut retry_count = 0;
        loop {
            if cancel.is_cancelled() {
                return Err(AuthError::Cancelled);
            }
            let mut outgoing = Request::new(request.request.body().clone());
            *outgoing.method_mut() = request.request.method().clone();
            *outgoing.uri_mut() = request.request.uri().clone();
            *outgoing.version_mut() = request.request.version();
            *outgoing.headers_mut() = request.request.headers().clone();
            let bearer = format!("Bearer {}", token.expose_secret());
            outgoing.headers_mut().insert(
                AUTHORIZATION,
                bearer.parse().map_err(|_| AuthError::Config)?,
            );
            match self.transport.execute(outgoing, cancel).await {
                Ok(response) if response.status().is_redirection() => {
                    return Err(AuthError::RedirectRefused);
                }
                Ok(response) if response.status() == http::StatusCode::UNAUTHORIZED => {
                    if refreshed
                        || !provider.refreshable()
                        || !request.replayable_body
                        || !request.allow_auth_replay
                    {
                        return Err(AuthError::AuthRequired);
                    }
                    if cancel.is_cancelled() {
                        return Err(AuthError::Cancelled);
                    }
                    token = provider.token(true).await?;
                    refreshed = true;
                }
                Ok(response) => return Ok(response),
                Err(HttpxError::Cancelled) => return Err(AuthError::Cancelled),
                Err(error @ HttpxError::RedirectRefused { .. }) => {
                    let _ = error;
                    return Err(AuthError::RedirectRefused);
                }
                Err(HttpxError::Transport { failure, source }) => match failure
                    .write_retry_decision(request.safe_method && request.replayable_body)
                {
                    WriteRetryDecision::Unknown => return Err(AuthError::UnknownOutcome),
                    WriteRetryDecision::Retry
                        if retry_count == 0 && failure.stage != Stage::Response =>
                    {
                        retry_count += 1
                    }
                    _ => {
                        return Err(AuthError::Transport(HttpxError::Transport {
                            failure,
                            source,
                        }));
                    }
                },
                Err(error) => return Err(AuthError::Transport(error)),
            }
        }
    }
}
