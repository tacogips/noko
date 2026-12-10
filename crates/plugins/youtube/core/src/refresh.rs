//! Single-flight token refresh with an expiry margin.
use noko_oauth::SecretString;
use std::future::Future;
use tokio::sync::Mutex;

/// Cached credential and its expiry in Unix seconds.
#[derive(Clone)]
pub struct CachedToken {
    pub access_token: SecretString,
    pub expires_at: u64,
}

/// Serializes refreshes and rechecks expiry after acquiring the lock.
#[derive(Default)]
pub struct TokenCache {
    token: Mutex<Option<CachedToken>>,
}

impl TokenCache {
    /// Return a fresh token, refreshing once when missing or within 60 seconds of expiry.
    pub async fn get_or_refresh<E, F, Fut>(&self, now: u64, refresh: F) -> Result<SecretString, E>
    where
        F: FnOnce() -> Fut,
        Fut: Future<Output = Result<CachedToken, E>>,
    {
        let mut token = self.token.lock().await;
        if let Some(current) = token
            .as_ref()
            .filter(|value| value.expires_at > now.saturating_add(60))
        {
            return Ok(current.access_token.clone());
        }
        let new = refresh().await?;
        let result = new.access_token.clone();
        *token = Some(new);
        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[tokio::test]
    async fn concurrent_calls_share_refresh() {
        let cache = TokenCache::default();
        let calls = AtomicUsize::new(0);
        let refresh = || async {
            calls.fetch_add(1, Ordering::SeqCst);
            Ok::<_, ()>(CachedToken {
                access_token: SecretString::new("token"),
                expires_at: 200,
            })
        };
        let (first, second) = tokio::join!(
            cache.get_or_refresh(0, refresh),
            cache.get_or_refresh(0, refresh)
        );
        assert_eq!(first.unwrap().expose_secret(), "token");
        assert_eq!(second.unwrap().expose_secret(), "token");
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }
}
