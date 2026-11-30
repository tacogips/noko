//! Serialized, single-use browser redirect continuations.
use super::*;
use crate::transport::{GuardedHop, HopContinuation, HopSession};
use std::collections::{HashMap, HashSet};

/// Type-erased chain supplied by the guarded transport.
pub trait BrowserHopSession {
    fn start<'a>(
        &'a mut self,
        url: &'a str,
        budget: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<GuardedHop, FetchError>> + Send + 'a>>;
    fn advance<'a>(
        &'a mut self,
        continuation: HopContinuation,
        budget: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<GuardedHop, FetchError>> + Send + 'a>>;
}
impl<R: Resolver> BrowserHopSession for HopSession<'_, R> {
    fn start<'a>(
        &'a mut self,
        url: &'a str,
        budget: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<GuardedHop, FetchError>> + Send + 'a>> {
        Box::pin(HopSession::start(self, url, budget))
    }
    fn advance<'a>(
        &'a mut self,
        continuation: HopContinuation,
        budget: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<GuardedHop, FetchError>> + Send + 'a>> {
        Box::pin(HopSession::advance(self, continuation, budget))
    }
}
type Key = (String, String);
struct Pending<'a> {
    chain: Box<dyn BrowserHopSession + Send + 'a>,
    continuation: HopContinuation,
    url: String,
    method: String,
    resource_type: String,
    frame: String,
}
#[derive(Default)]
pub(super) struct PendingHops<'a> {
    pending: HashMap<Key, Pending<'a>>,
    seen: HashSet<Key>,
}
impl PendingHops<'_> {
    pub(super) fn register_initial(&mut self, target: &str, id: &str) -> Result<(), BrowserError> {
        if !self.seen.insert((target.to_owned(), id.to_owned())) {
            return Err(BrowserError::Failed);
        }
        Ok(())
    }
}
pub(super) struct HopRequest<'a> {
    pub route: RouteRequest<'a>,
    pub target: &'a str,
    pub id: &'a str,
    pub predecessor: Option<&'a str>,
    pub frame: &'a str,
}
fn network_url(raw: &str) -> Result<String, BrowserError> {
    let mut url = crate::url::parse_destination(raw, &[]).map_err(|_| BrowserError::Blocked)?;
    url.set_fragment(None);
    Ok(url.to_string())
}
impl<'a, F: GuardedFetch> Mediator<'a, F> {
    pub(super) async fn route_hop(
        &mut self,
        request: HopRequest<'_>,
    ) -> Result<FetchResponse, BrowserError> {
        if self.failed
            || [request.target, request.id, request.frame]
                .iter()
                .any(|s| s.is_empty() || s.len() > 512)
            || request
                .predecessor
                .is_some_and(|s| s.is_empty() || s.len() > 512)
        {
            self.failed = true;
            return Err(BrowserError::Failed);
        }
        let key = (request.target.to_owned(), request.id.to_owned());
        if self.hops.seen.len() >= MAX_REQUESTS * 2 || !self.hops.seen.insert(key.clone()) {
            self.failed = true;
            return Err(BrowserError::Failed);
        }
        if matches!(request.route.resource_type, "image" | "media" | "font") {
            return Err(BrowserError::Blocked);
        }
        let method = match request.route.method {
            "GET" => Method::Get,
            "HEAD" => Method::Head,
            _ => return Err(BrowserError::Blocked),
        };
        let timeout = self
            .deadline
            .saturating_duration_since(tokio::time::Instant::now());
        if timeout < Duration::from_millis(1) {
            self.failed = true;
            return Err(BrowserError::Failed);
        }
        let outcome = if let Some(predecessor) = request.predecessor {
            let old_key = (request.target.to_owned(), predecessor.to_owned());
            let mut pending = match self.hops.pending.remove(&old_key) {
                Some(pending) => pending,
                None => {
                    self.failed = true;
                    return Err(BrowserError::Failed);
                }
            };
            let actual_url = match network_url(request.route.url) {
                Ok(url) => url,
                Err(_) => {
                    self.failed = true;
                    return Err(BrowserError::Failed);
                }
            };
            if pending.url != actual_url
                || pending.method != request.route.method
                || pending.resource_type != request.route.resource_type
                || pending.frame != request.frame
            {
                self.failed = true;
                return Err(BrowserError::Failed);
            }
            let result = pending
                .chain
                .advance(pending.continuation, &mut self.budget)
                .await;
            (pending.chain, result)
        } else {
            let options = FetchOptions {
                method,
                timeout,
                body_limit: MAX_RESPONSE_BYTES,
                blocked_hosts: self.blocked_hosts,
                allowed_url_pattern: self.allowed_url_pattern,
                if_none_match: None,
                if_modified_since: None,
            };
            if self.fetcher.terminal_fixture_only() {
                let result = self
                    .fetcher
                    .fetch(request.route.url, &options, self.cancel, &mut self.budget)
                    .await;
                return match result {
                    Ok(mut response)
                        if matches!(response.status, 200 | 304)
                            && network_url(&response.url)
                                .ok()
                                .zip(network_url(request.route.url).ok())
                                .is_some_and(|(actual, requested)| actual == requested) =>
                    {
                        response.headers.remove(hyper::header::SET_COOKIE);
                        Ok(response)
                    }
                    _ => {
                        self.failed = true;
                        Err(BrowserError::Failed)
                    }
                };
            }
            let mut chain = self
                .fetcher
                .hop_session(options, self.cancel)
                .map_err(BrowserError::Fetch)?;
            let result = chain.start(request.route.url, &mut self.budget).await;
            (chain, result)
        };
        match outcome {
            (_, Ok(GuardedHop::Terminal(mut response))) => {
                response.headers.remove(hyper::header::SET_COOKIE);
                Ok(response)
            }
            (
                chain,
                Ok(GuardedHop::Redirect {
                    mut response,
                    continuation,
                }),
            ) => {
                let url = network_url(continuation.url().as_str())?;
                if self.hops.pending.len() >= MAX_REQUESTS {
                    self.failed = true;
                    return Err(BrowserError::Failed);
                }
                self.hops.pending.insert(
                    key,
                    Pending {
                        chain,
                        continuation,
                        url,
                        method: request.route.method.to_owned(),
                        resource_type: request.route.resource_type.to_owned(),
                        frame: request.frame.to_owned(),
                    },
                );
                response.headers.remove(hyper::header::SET_COOKIE);
                Ok(response)
            }
            (_, Err(error)) => {
                self.failed = true;
                Err(BrowserError::Fetch(error))
            }
        }
    }
}
