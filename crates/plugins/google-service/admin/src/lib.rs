#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

pub mod http;

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_fsafe::{FsafeError, PrivateDirOptions, Root, ensure_private_dir};
use ring::{digest, hmac};
use serde::{Deserialize, Serialize};
use std::path::Path;

/// A signed billing change, including the state observed when it was planned.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BillingPlan {
    pub plan_id: String,
    pub project: String,
    /// The desired billing account, or an empty string to unlink.
    pub billing_account: String,
    pub fingerprint: String,
    pub issued_at: u64,
    pub expires_at: u64,
    pub digest: String,
    pub signature: String,
}

#[derive(Debug, thiserror::Error)]
pub enum BillingError {
    #[error("invalid billing plan")]
    InvalidPlan,
    #[error("invalid billing plan digest")]
    InvalidDigest,
    #[error("invalid billing plan signature")]
    InvalidSignature,
    #[error("billing plan expired")]
    Expired,
    #[error("billing state changed since planning")]
    FingerprintDrift,
    #[error("billing plan already consumed")]
    AlreadyConsumed,
    #[error("billing replay store error: {0}")]
    Store(#[from] FsafeError),
    #[error("billing provider error")]
    Provider,
}

#[derive(Serialize)]
struct Payload<'a> {
    plan_id: &'a str,
    project: &'a str,
    billing_account: &'a str,
    fingerprint: &'a str,
    issued_at: u64,
    expires_at: u64,
}

impl BillingPlan {
    fn payload(&self) -> Result<Vec<u8>, BillingError> {
        serde_json::to_vec(&Payload {
            plan_id: &self.plan_id,
            project: &self.project,
            billing_account: &self.billing_account,
            fingerprint: &self.fingerprint,
            issued_at: self.issued_at,
            expires_at: self.expires_at,
        })
        .map_err(|_| BillingError::InvalidPlan)
    }
}

/// Create a signed plan; `ttl` is in seconds and must be between 60 and 3600.
pub fn plan_billing_change(
    project: &str,
    billing_account: &str,
    fingerprint: &str,
    now: u64,
    ttl: u64,
    key: &[u8],
) -> Result<BillingPlan, BillingError> {
    if key.len() < 32
        || !(60..=3600).contains(&ttl)
        || noko_plugin_gservice_read::iam_permissions_path(project).is_none()
        || fingerprint.is_empty()
    {
        return Err(BillingError::InvalidPlan);
    }
    let mut plan = BillingPlan {
        plan_id: uuid::Uuid::new_v4().to_string(),
        project: project.to_owned(),
        billing_account: billing_account.to_owned(),
        fingerprint: fingerprint.to_owned(),
        issued_at: now,
        expires_at: now.checked_add(ttl).ok_or(BillingError::InvalidPlan)?,
        digest: String::new(),
        signature: String::new(),
    };
    plan.digest =
        URL_SAFE_NO_PAD.encode(digest::digest(&digest::SHA256, &plan.payload()?).as_ref());
    plan.signature = URL_SAFE_NO_PAD.encode(
        hmac::sign(
            &hmac::Key::new(hmac::HMAC_SHA256, key),
            plan.digest.as_bytes(),
        )
        .as_ref(),
    );
    Ok(plan)
}

/// Provider operations used during apply. Implementations must make one update attempt.
pub trait BillingBackend {
    fn fingerprint(&mut self, project: &str) -> Result<String, BillingError>;
    fn update(&mut self, project: &str, billing_account: &str) -> Result<(), BillingError>;
}

/// Authenticate a plan and consume it before sending the billing update.
pub fn apply_billing_change(
    plan: &BillingPlan,
    key: &[u8],
    now: u64,
    replay_dir: &Path,
    backend: &mut impl BillingBackend,
) -> Result<(), BillingError> {
    verify_plan(plan, key, now)?;
    if backend.fingerprint(&plan.project)? != plan.fingerprint {
        return Err(BillingError::FingerprintDrift);
    }
    consume_plan(plan, replay_dir)?;
    backend.update(&plan.project, &plan.billing_account)
}

fn verify_plan(plan: &BillingPlan, key: &[u8], now: u64) -> Result<(), BillingError> {
    let ttl = plan
        .expires_at
        .checked_sub(plan.issued_at)
        .ok_or(BillingError::InvalidPlan)?;
    if key.len() < 32
        || !(60..=3600).contains(&ttl)
        || noko_plugin_gservice_read::iam_permissions_path(&plan.project).is_none()
        || plan.fingerprint.is_empty()
        || uuid::Uuid::parse_str(&plan.plan_id).is_err()
        || now < plan.issued_at
    {
        return Err(BillingError::InvalidPlan);
    }
    let actual = URL_SAFE_NO_PAD.encode(digest::digest(&digest::SHA256, &plan.payload()?).as_ref());
    if actual != plan.digest {
        return Err(BillingError::InvalidDigest);
    }
    let signature = URL_SAFE_NO_PAD
        .decode(&plan.signature)
        .map_err(|_| BillingError::InvalidSignature)?;
    hmac::verify(
        &hmac::Key::new(hmac::HMAC_SHA256, key),
        plan.digest.as_bytes(),
        &signature,
    )
    .map_err(|_| BillingError::InvalidSignature)?;
    if now >= plan.expires_at {
        return Err(BillingError::Expired);
    }
    Ok(())
}

fn consume_plan(plan: &BillingPlan, replay_dir: &Path) -> Result<(), BillingError> {
    ensure_private_dir(replay_dir, &PrivateDirOptions::platform_defaults())?;
    let root = Root::open(replay_dir, true, None)?;
    // Both names are derived from an authenticated UUID; rename is atomic and no-replace.
    let staged = format!("staged-{}", plan.plan_id);
    let consumed = format!("consumed-{}", plan.plan_id);
    root.write_atomic(&staged, b"", 0o600)?;
    match root.rename_exclusive(&staged, &consumed) {
        Ok(()) => (),
        Err(FsafeError::AlreadyExists) => return Err(BillingError::AlreadyConsumed),
        Err(error) => {
            // Another apply may have renamed the shared staging file first.
            if root.read_file(&consumed, 0).is_ok() {
                return Err(BillingError::AlreadyConsumed);
            }
            return Err(error.into());
        }
    }
    // write_atomic syncs the parent directory after its rename. This also makes
    // the preceding exclusive consumed-marker rename durable before the PUT.
    root.write_atomic(&format!("sync-{}", plan.plan_id), b"", 0o600)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct Backend {
        fingerprint: String,
        updates: usize,
    }
    impl BillingBackend for Backend {
        fn fingerprint(&mut self, _: &str) -> Result<String, BillingError> {
            Ok(self.fingerprint.clone())
        }
        fn update(&mut self, _: &str, _: &str) -> Result<(), BillingError> {
            self.updates += 1;
            Ok(())
        }
    }

    #[test]
    fn invalid_plans_never_consume_or_update_and_replay_is_rejected() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().canonicalize().unwrap().join("replay");
        let key = [7_u8; 32];
        let plan = plan_billing_change("projects/p", "billingAccounts/a", "before", 100, 60, &key)
            .unwrap();
        let mut backend = Backend {
            fingerprint: "before".into(),
            updates: 0,
        };
        let mut tampered = plan.clone();
        tampered.billing_account.push('x');
        assert!(matches!(
            apply_billing_change(&tampered, &key, 101, &dir, &mut backend),
            Err(BillingError::InvalidDigest)
        ));
        let mut tampered = plan.clone();
        tampered.signature = URL_SAFE_NO_PAD.encode([0_u8; 32]);
        assert!(matches!(
            apply_billing_change(&tampered, &key, 101, &dir, &mut backend),
            Err(BillingError::InvalidSignature)
        ));
        assert!(matches!(
            apply_billing_change(&plan, &key, 160, &dir, &mut backend),
            Err(BillingError::Expired)
        ));
        backend.fingerprint = "changed".into();
        assert!(matches!(
            apply_billing_change(&plan, &key, 101, &dir, &mut backend),
            Err(BillingError::FingerprintDrift)
        ));
        assert!(!dir.exists());
        assert_eq!(backend.updates, 0);
        backend.fingerprint = "before".into();
        apply_billing_change(&plan, &key, 101, &dir, &mut backend).unwrap();
        assert!(dir.join(format!("consumed-{}", plan.plan_id)).exists());
        assert!(matches!(
            apply_billing_change(&plan, &key, 102, &dir, &mut backend),
            Err(BillingError::AlreadyConsumed)
        ));
        assert_eq!(backend.updates, 1);
    }

    #[test]
    fn concurrent_applies_issue_at_most_one_update_after_marker() {
        use std::sync::{
            Arc, Barrier,
            atomic::{AtomicUsize, Ordering},
        };

        struct ConcurrentBackend {
            marker: std::path::PathBuf,
            sync: std::path::PathBuf,
            updates: Arc<AtomicUsize>,
            barrier: Arc<Barrier>,
        }
        impl BillingBackend for ConcurrentBackend {
            fn fingerprint(&mut self, _: &str) -> Result<String, BillingError> {
                self.barrier.wait();
                Ok("before".into())
            }
            fn update(&mut self, _: &str, _: &str) -> Result<(), BillingError> {
                assert!(self.marker.exists());
                assert!(self.sync.exists());
                self.updates.fetch_add(1, Ordering::SeqCst);
                Ok(())
            }
        }

        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().canonicalize().unwrap().join("replay");
        ensure_private_dir(&dir, &PrivateDirOptions::default()).unwrap();
        let key = [8_u8; 32];
        let plan = plan_billing_change("projects/p", "", "before", 100, 60, &key).unwrap();
        let updates = Arc::new(AtomicUsize::new(0));
        let barrier = Arc::new(Barrier::new(2));
        let results = std::thread::scope(|scope| {
            let mut handles = Vec::new();
            for _ in 0..2 {
                let mut backend = ConcurrentBackend {
                    marker: dir.join(format!("consumed-{}", plan.plan_id)),
                    sync: dir.join(format!("sync-{}", plan.plan_id)),
                    updates: updates.clone(),
                    barrier: barrier.clone(),
                };
                let plan = &plan;
                let dir = &dir;
                handles.push(
                    scope.spawn(move || apply_billing_change(plan, &key, 101, dir, &mut backend)),
                );
            }
            handles
                .into_iter()
                .map(|handle| handle.join().unwrap())
                .collect::<Vec<_>>()
        });
        assert_eq!(results.iter().filter(|result| result.is_ok()).count(), 1);
        assert_eq!(
            results
                .iter()
                .filter(|result| matches!(result, Err(BillingError::AlreadyConsumed)))
                .count(),
            1
        );
        assert_eq!(updates.load(Ordering::SeqCst), 1);
    }
}
