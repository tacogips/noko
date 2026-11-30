//! Bounded DNS admission for public HTTPS destinations.

use crate::{
    address::is_public_ip,
    url::{AdmissionError, parse_destination},
};
use std::{
    future::Future,
    io,
    net::{IpAddr, SocketAddr},
    pin::Pin,
    sync::Arc,
};
use tokio::{sync::Semaphore, time::Instant};
use tokio_util::sync::CancellationToken;

/// Injectable resolver boundary. Results must contain every address returned by DNS.
pub trait Resolver: Send + Sync + 'static {
    /// Resolve a hostname without applying address policy.
    fn lookup(&self, host: String)
    -> Pin<Box<dyn Future<Output = io::Result<Vec<IpAddr>>> + Send>>;
}

/// Production resolver using Tokio's system resolver.
pub struct SystemResolver;

impl Resolver for SystemResolver {
    fn lookup(
        &self,
        host: String,
    ) -> Pin<Box<dyn Future<Output = io::Result<Vec<IpAddr>>> + Send>> {
        Box::pin(async move {
            Ok(tokio::net::lookup_host((host.as_str(), 443))
                .await?
                .map(|addr| addr.ip())
                .collect())
        })
    }
}

/// Failure to obtain a safe pinned address.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResolveError {
    /// URL admission failed.
    Admission(AdmissionError),
    /// Lookup failed or its task terminated unexpectedly.
    Lookup,
    /// The answer count or an answer violated the address policy.
    BlockedDestination,
    /// The request was cancelled.
    Cancelled,
    /// The deadline elapsed.
    Deadline,
}

/// URL and pin produced together by admission; cannot be constructed by callers.
pub(crate) struct AdmittedDestination {
    pub(crate) url: ::url::Url,
    pub(crate) address: SocketAddr,
}

/// A resolver service whose clones share an eight-lookup limit.
pub struct ResolverService<R> {
    resolver: Arc<R>,
    permits: Arc<Semaphore>,
}

impl<R> Clone for ResolverService<R> {
    fn clone(&self) -> Self {
        Self {
            resolver: Arc::clone(&self.resolver),
            permits: Arc::clone(&self.permits),
        }
    }
}

impl<R: Resolver> ResolverService<R> {
    /// Construct a service using the provided resolver.
    pub fn new(resolver: R) -> Self {
        Self {
            resolver: Arc::new(resolver),
            permits: Arc::new(Semaphore::new(8)),
        }
    }

    /// Validate the destination and every answer, then pin the first answer on port 443.
    pub async fn resolve(
        &self,
        input: &str,
        blocked_hosts: &[&str],
        deadline: Instant,
        cancel: &CancellationToken,
    ) -> Result<SocketAddr, ResolveError> {
        Ok(self
            .admit(input, blocked_hosts, deadline, cancel)
            .await?
            .address)
    }

    pub(crate) async fn admit(
        &self,
        input: &str,
        blocked_hosts: &[&str],
        deadline: Instant,
        cancel: &CancellationToken,
    ) -> Result<AdmittedDestination, ResolveError> {
        let destination =
            parse_destination(input, blocked_hosts).map_err(ResolveError::Admission)?;
        if cancel.is_cancelled() {
            return Err(ResolveError::Cancelled);
        }
        if Instant::now() >= deadline {
            return Err(ResolveError::Deadline);
        }
        let host = destination.host().ok_or(ResolveError::Lookup)?;
        let name = match host {
            ::url::Host::Ipv4(ip) => {
                return Ok(AdmittedDestination {
                    address: SocketAddr::new(ip.into(), 443),
                    url: destination,
                });
            }
            ::url::Host::Ipv6(ip) => {
                return Ok(AdmittedDestination {
                    address: SocketAddr::new(ip.into(), 443),
                    url: destination,
                });
            }
            ::url::Host::Domain(name) => name.to_owned(),
        };
        let permit = tokio::select! {
            biased;
            () = cancel.cancelled() => return Err(ResolveError::Cancelled),
            () = tokio::time::sleep_until(deadline) => return Err(ResolveError::Deadline),
            result = self.permits.clone().acquire_owned() => result.map_err(|_| ResolveError::Lookup)?,
        };
        if cancel.is_cancelled() {
            return Err(ResolveError::Cancelled);
        }
        if Instant::now() >= deadline {
            return Err(ResolveError::Deadline);
        }
        let resolver = Arc::clone(&self.resolver);
        // The task owns the permit even if its caller times out or drops its future.
        let task = tokio::spawn(async move {
            let _permit = permit;
            resolver.lookup(name).await
        });
        let answers = tokio::select! {
            biased;
            () = cancel.cancelled() => return Err(ResolveError::Cancelled),
            () = tokio::time::sleep_until(deadline) => return Err(ResolveError::Deadline),
            result = task => result.map_err(|_| ResolveError::Lookup)?.map_err(|_| ResolveError::Lookup)?,
        };
        if answers.is_empty() || answers.len() > 128 || !answers.iter().copied().all(is_public_ip) {
            return Err(ResolveError::BlockedDestination);
        }
        Ok(AdmittedDestination {
            address: SocketAddr::new(answers[0], 443),
            url: destination,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        sync::atomic::{AtomicUsize, Ordering},
        time::Duration,
    };

    struct Fake {
        answers: Vec<IpAddr>,
        calls: Arc<AtomicUsize>,
        gate: Arc<Semaphore>,
    }
    impl Resolver for Fake {
        fn lookup(
            &self,
            _host: String,
        ) -> Pin<Box<dyn Future<Output = io::Result<Vec<IpAddr>>> + Send>> {
            let answers = self.answers.clone();
            let calls = self.calls.clone();
            let gate = self.gate.clone();
            Box::pin(async move {
                calls.fetch_add(1, Ordering::SeqCst);
                let permit = gate
                    .acquire()
                    .await
                    .map_err(|_| io::Error::other("closed"))?;
                permit.forget();
                Ok(answers)
            })
        }
    }
    fn fake(
        answers: Vec<IpAddr>,
        permits: usize,
    ) -> (ResolverService<Fake>, Arc<AtomicUsize>, Arc<Semaphore>) {
        let calls = Arc::new(AtomicUsize::new(0));
        let gate = Arc::new(Semaphore::new(permits));
        (
            ResolverService::new(Fake {
                answers,
                calls: calls.clone(),
                gate: gate.clone(),
            }),
            calls,
            gate,
        )
    }
    fn ip(s: &str) -> IpAddr {
        s.parse().unwrap()
    }
    fn deadline() -> Instant {
        Instant::now() + Duration::from_secs(30)
    }

    #[tokio::test]
    async fn all_answers_must_be_public_and_bounded() {
        for (answers, accepted) in [
            (vec![], false),
            (vec![ip("8.8.8.8"), ip("127.0.0.1")], false),
            (vec![ip("8.8.8.8"); 129], false),
            (vec![ip("::ffff:10.0.0.1")], false),
            (vec![ip("::ffff:8.8.8.8"), ip("1.1.1.1")], true),
            (vec![ip("8.8.8.8"); 128], true),
        ] {
            let first = answers.first().copied();
            let (service, _, _) = fake(answers, 1);
            let result = service
                .resolve(
                    "https://test.example",
                    &[],
                    deadline(),
                    &CancellationToken::new(),
                )
                .await;
            if accepted {
                assert_eq!(result, Ok(SocketAddr::new(first.unwrap(), 443)));
            } else {
                assert_eq!(result, Err(ResolveError::BlockedDestination));
            }
        }
    }

    #[tokio::test]
    async fn queued_cancellation_deadline_and_dropped_call_keep_limit() {
        let (service, calls, gate) = fake(vec![ip("8.8.8.8")], 0);
        let mut tasks = Vec::new();
        for _ in 0..8 {
            let service = service.clone();
            tasks.push(tokio::spawn(async move {
                service
                    .resolve(
                        "https://test.example",
                        &[],
                        deadline(),
                        &CancellationToken::new(),
                    )
                    .await
            }));
        }
        while calls.load(Ordering::SeqCst) < 8 {
            tokio::task::yield_now().await;
        }
        tasks.pop().unwrap().abort();
        let cancel = CancellationToken::new();
        cancel.cancel();
        assert_eq!(
            service
                .resolve("https://queued.example", &[], deadline(), &cancel)
                .await,
            Err(ResolveError::Cancelled)
        );
        assert_eq!(
            service
                .resolve(
                    "https://queued.example",
                    &[],
                    Instant::now(),
                    &CancellationToken::new()
                )
                .await,
            Err(ResolveError::Deadline)
        );
        assert_eq!(
            service
                .resolve(
                    "https://queued.example",
                    &[],
                    Instant::now() + Duration::from_millis(10),
                    &CancellationToken::new()
                )
                .await,
            Err(ResolveError::Deadline)
        );
        let queued_service = service.clone();
        let queued_cancel = CancellationToken::new();
        let token = queued_cancel.clone();
        let queued = tokio::spawn(async move {
            queued_service
                .resolve("https://queued.example", &[], deadline(), &token)
                .await
        });
        tokio::task::yield_now().await;
        queued_cancel.cancel();
        assert_eq!(queued.await.unwrap(), Err(ResolveError::Cancelled));
        assert_eq!(calls.load(Ordering::SeqCst), 8);
        gate.add_permits(8);
        for task in tasks {
            assert!(task.await.unwrap().is_ok());
        }
    }

    #[tokio::test]
    async fn active_cancellation_keeps_permit_until_lookup_returns() {
        let (service, calls, gate) = fake(vec![ip("8.8.8.8")], 0);
        let cancel = CancellationToken::new();
        let mut tasks = Vec::new();
        for _ in 0..8 {
            let service = service.clone();
            let token = cancel.clone();
            tasks.push(tokio::spawn(async move {
                service
                    .resolve("https://test.example", &[], deadline(), &token)
                    .await
            }));
        }
        while calls.load(Ordering::SeqCst) < 8 {
            tokio::task::yield_now().await;
        }
        cancel.cancel();
        for task in tasks {
            assert_eq!(task.await.unwrap(), Err(ResolveError::Cancelled));
        }
        let queued_service = service.clone();
        let queued = tokio::spawn(async move {
            queued_service
                .resolve(
                    "https://queued.example",
                    &[],
                    deadline(),
                    &CancellationToken::new(),
                )
                .await
        });
        tokio::task::yield_now().await;
        assert_eq!(calls.load(Ordering::SeqCst), 8);
        gate.add_permits(1);
        while calls.load(Ordering::SeqCst) < 9 {
            tokio::task::yield_now().await;
        }
        gate.add_permits(8);
        assert!(queued.await.unwrap().is_ok());
    }
}
