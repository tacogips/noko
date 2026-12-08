//! Production authentication sources for the host HTTP application.

use std::{sync::Arc, time::Instant};

use async_graphql::async_trait::async_trait;
use http::{HeaderMap, header};
use noko_clock::Clock;
use noko_graphql::Scope;
use noko_plugin::invocation::PluginInvocationRegistry;
use tokio::sync::Semaphore;
use tokio_util::task::AbortOnDropHandle;
use zeroize::Zeroizing;

use crate::{
    AuthenticatedPrincipal, PLUGIN_TOKEN_PREFIX, PluginAuthentication, PrincipalSourceError,
    PrincipalSources,
    api_keys::{ApiKeyStore, KeyPurpose},
    passkeys::{PasskeyError, PasskeyService},
    plugin_ingress::PluginIngress,
};

/// The browser cookie issued for a host passkey session.
pub const BROWSER_SESSION_COOKIE: &str = "noko_session";
const BROWSER_TOKEN_BYTES: usize = 43;
// Separate admission budgets keep a blocked API-key store from consuming the
// browser-session slots. Browser checks already serialize inside PasskeyService.
const CLIENT_CHECKS: usize = 8;
const BROWSER_CHECKS: usize = 4;

/// Browser authority assigned by the host for this listener.
#[derive(Debug, Clone, Copy)]
pub struct BrowserSessionPolicy {
    pub scope: Scope,
    pub authoring: bool,
}

/// Authentication backed by the live plugin registry and durable host credential stores.
pub struct HostPrincipalSources {
    ingress: PluginIngress,
    keys: Arc<ApiKeyStore>,
    browser: Option<(Arc<PasskeyService>, BrowserSessionPolicy)>,
    clock: Arc<dyn Clock>,
    client_checks: Arc<Semaphore>,
    browser_checks: Arc<Semaphore>,
}

impl HostPrincipalSources {
    /// Compose explicit wall and monotonic time sources with the credential stores.
    pub fn new(
        registry: PluginInvocationRegistry,
        keys: Arc<ApiKeyStore>,
        clock: Arc<dyn Clock>,
        monotonic_now: impl Fn() -> Instant + Send + Sync + 'static,
    ) -> Self {
        Self {
            ingress: PluginIngress::new(registry, monotonic_now),
            keys,
            browser: None,
            clock,
            client_checks: Arc::new(Semaphore::new(CLIENT_CHECKS)),
            browser_checks: Arc::new(Semaphore::new(BROWSER_CHECKS)),
        }
    }

    /// Enable browser-session resolution with an explicit authorization policy.
    #[must_use]
    pub fn with_browser(
        mut self,
        passkeys: Arc<PasskeyService>,
        policy: BrowserSessionPolicy,
    ) -> Self {
        self.browser = Some((passkeys, policy));
        self
    }

    /// Share exactly the same registry and monotonic time with another ingress transport.
    pub fn plugin_ingress(&self) -> &PluginIngress {
        &self.ingress
    }
}

#[async_trait]
impl PrincipalSources for HostPrincipalSources {
    async fn plugin_token(&self, bearer: &str) -> PluginAuthentication {
        self.ingress.dispatch_http(bearer)
    }

    async fn client_token(
        &self,
        bearer: &str,
    ) -> Result<Option<AuthenticatedPrincipal>, PrincipalSourceError> {
        if bearer.starts_with(PLUGIN_TOKEN_PREFIX) {
            return Ok(None);
        }
        let token = Zeroizing::new(bearer.to_owned());
        let keys = Arc::clone(&self.keys);
        let clock = Arc::clone(&self.clock);
        let unavailable = PrincipalSourceError::ClientCredentials;
        let Some(key) = check_credential(&self.client_checks, unavailable, move || {
            // Every store failure (corrupt, unavailable, over capacity) leaves
            // the credential unchecked. Only `Ok(None)` means it is invalid.
            keys.verify(&token, KeyPurpose::Client, None, clock.now())
                .map_err(|_| unavailable)
        })
        .await?
        else {
            return Ok(None);
        };
        // Waiting on the store lock can outlast the expiry in this snapshot.
        if key
            .expires_at
            .is_some_and(|expiry| self.clock.now() >= expiry)
        {
            return Ok(None);
        }
        Ok(Some(AuthenticatedPrincipal {
            id: key.id,
            scope: key.scope,
            authoring: false,
        }))
    }

    async fn browser_session(
        &self,
        headers: &HeaderMap,
    ) -> Result<Option<AuthenticatedPrincipal>, PrincipalSourceError> {
        let Some((passkeys, policy)) = self.browser.as_ref() else {
            return Ok(None);
        };
        let Some(token) = browser_token(headers) else {
            return Ok(None);
        };
        let token = Zeroizing::new(token.to_owned());
        let passkeys = Arc::clone(passkeys);
        let policy = *policy;
        let clock = Arc::clone(&self.clock);
        let unavailable = PrincipalSourceError::BrowserSessions;
        check_credential(&self.browser_checks, unavailable, move || {
            match passkeys.is_authenticated(&token, clock.now()) {
                Ok(user) => Ok(user.map(|user| AuthenticatedPrincipal {
                    id: user.id.to_string(),
                    scope: policy.scope,
                    authoring: policy.authoring,
                })),
                Err(PasskeyError::Unauthorized | PasskeyError::NotFound) => Ok(None),
                Err(_) => Err(unavailable),
            }
        })
        .await
    }
}

/// Run one blocking store check. A saturated or failed worker reports
/// `unavailable`, never an invalid credential.
async fn check_credential<T: Send + 'static>(
    slots: &Arc<Semaphore>,
    unavailable: PrincipalSourceError,
    check: impl FnOnce() -> Result<Option<T>, PrincipalSourceError> + Send + 'static,
) -> Result<Option<T>, PrincipalSourceError> {
    let permit = Arc::clone(slots)
        .try_acquire_owned()
        .map_err(|_| unavailable)?;
    let work = tokio::task::spawn_blocking(move || {
        // Blocking work that has started keeps its slot even after the
        // request is cancelled. A queued task may be aborted on drop.
        let _permit = permit;
        check()
    });
    AbortOnDropHandle::new(work)
        .await
        .map_err(|_| unavailable)?
}

fn browser_token(headers: &HeaderMap) -> Option<&str> {
    let mut selected = None;
    for value in headers.get_all(header::COOKIE) {
        for pair in value.to_str().ok()?.split(';') {
            let pair = pair.trim();
            let (name, token) = match pair.split_once('=') {
                Some((name, token)) => (name.trim(), token),
                None if pair == BROWSER_SESSION_COOKIE => return None,
                None => continue,
            };
            if name != BROWSER_SESSION_COOKIE {
                continue;
            }
            if token.len() != BROWSER_TOKEN_BYTES
                || !token
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
                || selected.replace(token).is_some()
            {
                return None;
            }
        }
    }
    selected
}

#[cfg(test)]
mod tests {
    #[cfg(unix)]
    use std::time::Duration;

    use super::*;

    #[test]
    fn browser_cookie_rejects_ambiguous_malformed_and_alias_names() {
        let token = "A".repeat(BROWSER_TOKEN_BYTES);
        let mut headers = HeaderMap::new();
        headers.append(
            header::COOKIE,
            format!("nearby=ignored; {BROWSER_SESSION_COOKIE}={token}")
                .parse()
                .unwrap(),
        );
        assert!(browser_token(&headers) == Some(token.as_str()));
        headers.append(
            header::COOKIE,
            format!("{BROWSER_SESSION_COOKIE}={token}").parse().unwrap(),
        );
        assert!(browser_token(&headers).is_none());
        headers.clear();
        headers.insert(header::COOKIE, "noko_session=malformed".parse().unwrap());
        assert!(browser_token(&headers).is_none());
        headers.insert(
            header::COOKIE,
            format!("riela_session={token}").parse().unwrap(),
        );
        assert!(browser_token(&headers).is_none());
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn timed_out_client_keeps_its_slot_until_the_store_lock_releases() {
        use held_store::*;
        use noko_flock::{LockFile, LockMode};
        use tokio::time::timeout;

        use crate::api_keys::ApiKeyIssue;

        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        let keys = Arc::new(ApiKeyStore::new(&home).unwrap());
        let instant = "2025-01-02T03:04:05Z".parse().unwrap();
        let issued = keys
            .issue(
                ApiKeyIssue {
                    name: "Credential admission fixture".to_owned(),
                    purpose: KeyPurpose::Client,
                    worker_id: None,
                    scope: Scope::Read,
                    expires_at: None,
                },
                instant,
            )
            .unwrap();
        let lock = LockFile::open(&home.join(".noko/nokoapp/api-auth/api-keys.lock")).unwrap();
        lock.lock(LockMode::Exclusive).unwrap();
        let clock = Arc::new(ObservingClock::new(instant));
        let mut sources = HostPrincipalSources::new(
            PluginInvocationRegistry::new(),
            keys,
            clock.clone(),
            Instant::now,
        )
        .with_browser(
            Arc::new(PasskeyService::new(&home, "http://localhost").unwrap()),
            BrowserSessionPolicy {
                scope: Scope::Read,
                authoring: false,
            },
        );
        sources.client_checks = Arc::new(Semaphore::new(1));

        let mut check = Box::pin(sources.client_token(&issued.token));
        timeout(WAIT, async {
            tokio::select! {
                _ = &mut check => panic!("held store lock did not stall the credential check"),
                () = clock.entered.notified() => {},
            }
        })
        .await
        .unwrap();
        assert!(
            timeout(Duration::from_millis(5), &mut check).await.is_err(),
            "authentication completed while the durable store was still locked"
        );
        drop(check);
        assert!(matches!(
            timeout(WAIT, sources.client_token(&issued.token))
                .await
                .unwrap(),
            Err(PrincipalSourceError::ClientCredentials)
        ));
        assert_eq!(clock.calls(), 1);

        let mut headers = HeaderMap::new();
        headers.insert(
            header::COOKIE,
            format!(
                "{BROWSER_SESSION_COOKIE}={}",
                "A".repeat(BROWSER_TOKEN_BYTES)
            )
            .parse()
            .unwrap(),
        );
        assert!(matches!(
            timeout(WAIT, sources.browser_session(&headers))
                .await
                .unwrap(),
            Ok(None)
        ));
        assert_eq!(clock.calls(), 2);

        lock.unlock().unwrap();
        let returned = timeout(WAIT, Arc::clone(&sources.client_checks).acquire_owned())
            .await
            .unwrap()
            .unwrap();
        drop(returned);
        let authenticated = timeout(WAIT, sources.client_token(&issued.token))
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(authenticated.id, issued.record.id);
        assert_eq!(authenticated.scope, Scope::Read);
        assert_eq!(clock.calls(), 3);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn client_key_expiring_while_store_is_locked_is_not_authenticated() {
        use held_store::*;
        use noko_flock::{LockFile, LockMode};
        use tokio::time::timeout;

        use crate::api_keys::ApiKeyIssue;

        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        let keys = Arc::new(ApiKeyStore::new(&home).unwrap());
        let instant = "2025-01-02T03:04:05Z".parse().unwrap();
        let expiry = "2025-01-02T03:04:06Z".parse().unwrap();
        let fresh_expiry = "2025-01-02T03:04:07Z".parse().unwrap();
        let issue = |expires_at| {
            keys.issue(
                ApiKeyIssue {
                    name: "Expiring client fixture".to_owned(),
                    purpose: KeyPurpose::Client,
                    worker_id: None,
                    scope: Scope::Read,
                    expires_at: Some(expires_at),
                },
                instant,
            )
            .unwrap()
        };
        let expiring = issue(expiry);
        let fresh = issue(fresh_expiry);
        let clock = Arc::new(ObservingClock::new(instant));
        let sources = HostPrincipalSources::new(
            PluginInvocationRegistry::new(),
            keys,
            clock.clone(),
            Instant::now,
        );

        let lock = LockFile::open(&home.join(".noko/nokoapp/api-auth/api-keys.lock")).unwrap();
        lock.lock(LockMode::Exclusive).unwrap();
        let mut check = Box::pin(sources.client_token(&expiring.token));
        timeout(WAIT, async {
            tokio::select! {
                _ = &mut check => panic!("held store lock did not stall the credential check"),
                () = clock.entered.notified() => {},
            }
        })
        .await
        .unwrap();
        assert!(timeout(Duration::from_millis(5), &mut check).await.is_err());
        clock.set(expiry);
        drop(lock);
        assert!(matches!(timeout(WAIT, check).await.unwrap(), Ok(None)));

        let authenticated = timeout(WAIT, sources.client_token(&fresh.token))
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(authenticated.id, fresh.record.id);
        assert_eq!(authenticated.scope, Scope::Read);
    }

    #[cfg(unix)]
    mod held_store {
        use std::{
            future::{Future, pending},
            pin::Pin,
            sync::{
                Mutex,
                atomic::{AtomicUsize, Ordering},
            },
            time::Duration,
        };

        use noko_clock::InstantUtc;
        use tokio::sync::Notify;

        use super::Clock;

        pub(super) const WAIT: Duration = Duration::from_secs(2);

        pub(super) struct ObservingClock {
            instant: Mutex<InstantUtc>,
            calls: AtomicUsize,
            pub(super) entered: Notify,
        }

        impl Clock for ObservingClock {
            fn now(&self) -> InstantUtc {
                let sampled = *self.instant.lock().unwrap();
                self.calls.fetch_add(1, Ordering::Relaxed);
                self.entered.notify_one();
                sampled
            }

            fn sleep(&self, _: Duration) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
                Box::pin(pending())
            }

            fn sleep_until(&self, _: InstantUtc) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
                Box::pin(pending())
            }
        }

        impl ObservingClock {
            pub(super) fn new(instant: InstantUtc) -> Self {
                Self {
                    instant: Mutex::new(instant),
                    calls: AtomicUsize::new(0),
                    entered: Notify::new(),
                }
            }

            pub(super) fn set(&self, instant: InstantUtc) {
                *self.instant.lock().unwrap() = instant;
            }

            pub(super) fn calls(&self) -> usize {
                self.calls.load(Ordering::Relaxed)
            }
        }
    }
}
