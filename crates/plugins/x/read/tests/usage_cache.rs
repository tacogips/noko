//! Private durable usage observation contracts for invented data.

#![cfg(unix)]

use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use http::StatusCode;
use noko_clock::InstantUtc;
use noko_flock::{LockFile, LockMode};
use noko_plugin_x_core::env::Secret;
use noko_plugin_x_read::{
    recent_search::execute::{ObservedResource, ResourceKind, ResourceUsage},
    usage_cache::{UsageCacheStatus, UsageScope, record_usage},
};
use serde_json::Value;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

const SNAPSHOT: &str = "x-gateway-usage-v1.jsonl";
const LOCK: &str = "x-gateway-usage-v1.lock";
const EARLY: &str = "2024-01-01T00:00:00Z";
const HASH: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

fn time(value: &str) -> InstantUtc {
    value.parse().unwrap()
}

fn private_state() -> (tempfile::TempDir, PathBuf) {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
    (temp, path)
}

fn scope(label: &str) -> UsageScope {
    UsageScope::new(Some(label), None).unwrap()
}

fn usage(rows: usize) -> ResourceUsage {
    let mut observation = ResourceUsage::unclassified(Some(StatusCode::OK));
    observation.unclassified_resources = 0;
    observation.resources = vec![
        ObservedResource {
            kind: ResourceKind::Post,
            id_hash: HASH.to_owned(),
            utc_day: "2024-01-01".to_owned(),
        };
        rows
    ];
    observation
}

async fn record(
    path: &Path,
    scope: &UsageScope,
    observation: Option<&ResourceUsage>,
    now: &str,
) -> UsageCacheStatus {
    record_usage(
        path,
        scope,
        observation,
        time(now),
        Instant::now() + Duration::from_secs(8),
        &CancellationToken::new(),
    )
    .await
}

fn records(path: &Path) -> Vec<Value> {
    let raw = fs::read_to_string(path.join(SNAPSHOT)).unwrap();
    raw.lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect()
}

#[tokio::test]
async fn records_success_failed_transport_and_finite_statuses_without_raw_identity() {
    let (_temp, path) = private_state();
    let credential = Secret::new("fixture-secret-auth".to_owned());
    let explicit = UsageScope::new(Some("fixture-app.private"), Some(&credential)).unwrap();
    let fingerprint = UsageScope::new(None, Some(&credential)).unwrap();
    let response = usage(2);
    let failure = ResourceUsage::unclassified(Some(StatusCode::TOO_MANY_REQUESTS));
    let disconnect = ResourceUsage::unclassified(None);
    let mut invalid = usage(1);
    invalid.resources[0].id_hash = "invented-raw-profile".to_owned();
    for (scope, observation, expected) in [
        (&explicit, Some(&response), UsageCacheStatus::Stored),
        (&fingerprint, Some(&failure), UsageCacheStatus::Stored),
        (&fingerprint, Some(&disconnect), UsageCacheStatus::Stored),
        (&explicit, None, UsageCacheStatus::Unsupported),
        (&explicit, Some(&invalid), UsageCacheStatus::Invalid),
    ] {
        assert_eq!(record(&path, scope, observation, EARLY).await, expected);
    }
    let raw = fs::read_to_string(path.join(SNAPSHOT)).unwrap();
    for marker in [
        "fixture-secret-auth",
        "fixture-app.private",
        "invented-raw-profile",
    ] {
        assert!(!raw.contains(marker));
    }
    let rows = records(&path);
    assert_eq!(rows.len(), 5);
    assert_eq!(
        rows[0]["applicationScope"],
        "0f250c314b151d27385a69da6e5cd7472a4a4c54d1d6bd3146871145d06bd363"
    );
    assert_eq!(rows[0]["scopeKind"], "configured-application");
    assert_eq!(rows[0]["observation"]["billingStatus"], "not-reported");
    assert_eq!(
        rows[0]["observation"]["resources"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    assert_eq!(
        rows[1]["applicationScope"],
        "354c42b7be916a71f0e3f5f3de2f352cace4292189ebd3fd5202829d4324c813"
    );
    assert_eq!(rows[1]["scopeKind"], "credential");
    assert_eq!(rows[1]["observation"]["httpResponses"], 1);
    assert_eq!(rows[1]["observation"]["successfulResponses"], 0);
    assert_eq!(rows[2]["observation"]["httpResponses"], 0);
    assert_eq!(rows[2]["observation"]["unclassifiedResources"], 1);
    assert_eq!(rows[3]["telemetryStatus"], "unsupported");
    assert!(rows[3]["observation"].is_null());
    assert_eq!(rows[4]["telemetryStatus"], "invalid");
    assert!(rows[4]["observation"].is_null());
    for file in [SNAPSHOT, LOCK] {
        assert_eq!(
            fs::metadata(path.join(file)).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
    for invalid in ["", "space name", "path/name", "日"] {
        assert_eq!(
            UsageScope::new(Some(invalid), Some(&credential)).unwrap_err(),
            UsageCacheStatus::Invalid
        );
    }
    assert_eq!(
        UsageScope::new(Some(&"a".repeat(129)), None).unwrap_err(),
        UsageCacheStatus::Invalid
    );
    assert_eq!(
        UsageScope::new(None, None).unwrap_err(),
        UsageCacheStatus::Unavailable
    );
}

#[tokio::test]
async fn concurrent_instances_preserve_rows_and_prune_exact_35_day_cutoff() {
    let (_temp, path) = private_state();
    let expired = time(EARLY).timestamp_micros();
    let fresh = "2024-01-01T00:00:00.000001Z";
    let left = scope("left");
    assert_eq!(
        record(&path, &left, Some(&usage(0)), EARLY).await,
        UsageCacheStatus::Stored
    );
    assert_eq!(
        record(&path, &left, Some(&usage(0)), fresh).await,
        UsageCacheStatus::Stored
    );

    let path = Arc::new(path);
    let start = Arc::new(tokio::sync::Barrier::new(8));
    let mut tasks = Vec::new();
    for index in 0..8 {
        let start = Arc::clone(&start);
        let path = Arc::clone(&path);
        tasks.push(tokio::spawn(async move {
            start.wait().await;
            record(
                &path,
                &scope(&format!("writer_{index}")),
                Some(&usage(0)),
                "2024-02-05T00:00:00Z",
            )
            .await
        }));
    }
    for task in tasks {
        assert_eq!(task.await.unwrap(), UsageCacheStatus::Stored);
    }
    let rows = records(&path);
    assert_eq!(rows.len(), 9);
    assert_eq!(rows[0]["recordedAtMicros"], expired + 1);
    let app_scopes = rows
        .iter()
        .map(|row| row["applicationScope"].as_str().unwrap())
        .collect::<std::collections::BTreeSet<_>>();
    assert_eq!(app_scopes.len(), 9);
}

#[tokio::test]
async fn capacity_evicts_the_oldest_and_rejects_an_unstorable_single_observation() {
    let (_temp, path) = private_state();
    let partition = scope("retention");
    let large = usage(50_000);
    for now in [EARLY, "2024-01-02T00:00:00Z"] {
        assert_eq!(
            record(&path, &partition, Some(&large), now).await,
            UsageCacheStatus::Stored
        );
    }
    let bytes = fs::read(path.join(SNAPSHOT)).unwrap();
    assert!(bytes.len() <= 10 * 1024 * 1024);
    let rows = records(&path);
    assert_eq!(rows.len(), 1);
    assert_eq!(
        rows[0]["recordedAtMicros"],
        time("2024-01-02T00:00:00Z").timestamp_micros()
    );
    let too_large = usage(100_000);
    assert_eq!(
        record(&path, &partition, Some(&too_large), "2024-01-03T00:00:00Z").await,
        UsageCacheStatus::Unavailable
    );
    assert_eq!(fs::read(path.join(SNAPSHOT)).unwrap(), bytes);
}

#[tokio::test]
async fn retention_allows_small_clock_corrections_and_rejects_invalid_timestamps() {
    let (_temp, path) = private_state();
    let partition = scope("clock");
    for now in ["2024-01-01T00:04:00Z", "2024-01-01T00:06:00Z", EARLY] {
        assert_eq!(
            record(&path, &partition, Some(&usage(0)), now).await,
            UsageCacheStatus::Stored
        );
    }
    let retained = records(&path);
    assert_eq!(retained.len(), 2);
    assert_eq!(
        retained[1]["recordedAtMicros"],
        time("2024-01-01T00:04:00Z").timestamp_micros()
    );

    let mut impossible = retained[0].clone();
    impossible["recordedAtMicros"] = i64::MAX.into();
    let bytes = format!("{impossible}\n");
    fs::write(path.join(SNAPSHOT), bytes.as_bytes()).unwrap();
    assert_eq!(
        record(&path, &partition, Some(&usage(0)), EARLY).await,
        UsageCacheStatus::Unavailable
    );
    assert_eq!(fs::read(path.join(SNAPSHOT)).unwrap(), bytes.as_bytes());
}

#[tokio::test]
async fn corrupt_and_untrusted_paths_are_unavailable_without_overwriting_evidence() {
    let (_temp, path) = private_state();
    let partition = scope("private");
    let observation = usage(1);
    let snapshot = path.join(SNAPSHOT);
    let corrupt = b"{\"invented\":\"do not replace\"}\n";
    fs::write(&snapshot, corrupt).unwrap();
    fs::set_permissions(&snapshot, fs::Permissions::from_mode(0o600)).unwrap();
    assert_eq!(
        record(&path, &partition, Some(&observation), EARLY).await,
        UsageCacheStatus::Unavailable
    );
    assert_eq!(fs::read(&snapshot).unwrap(), corrupt);

    fs::remove_file(&snapshot).unwrap();
    let outside = path.join("other");
    fs::write(&outside, b"fixture outside").unwrap();
    symlink(&outside, &snapshot).unwrap();
    assert_eq!(
        record(&path, &partition, Some(&observation), EARLY).await,
        UsageCacheStatus::Unavailable
    );
    assert_eq!(fs::read(&outside).unwrap(), b"fixture outside");
    assert!(fs::symlink_metadata(&snapshot).unwrap().is_symlink());

    assert_eq!(
        record(Path::new("."), &partition, Some(&observation), EARLY).await,
        UsageCacheStatus::Unavailable
    );
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
    assert_eq!(
        record(&path, &partition, Some(&observation), EARLY).await,
        UsageCacheStatus::Unavailable
    );
}

#[tokio::test]
async fn held_lock_respects_deadline_and_cancellation_without_a_late_write() {
    let (_temp, path) = private_state();
    let partition = scope("held_lock");
    assert_eq!(
        record(&path, &partition, Some(&usage(0)), EARLY).await,
        UsageCacheStatus::Stored
    );
    let lock = LockFile::from_file(
        fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(path.join(LOCK))
            .unwrap(),
    );
    assert!(lock.try_lock(LockMode::Exclusive).unwrap());
    let before = fs::read(path.join(SNAPSHOT)).unwrap();
    let observation = usage(1);
    for (wait, cancel_after) in [
        (Duration::from_millis(80), None),
        (Duration::from_secs(3), Some(Duration::from_millis(35))),
    ] {
        let cancel = CancellationToken::new();
        if let Some(delay) = cancel_after {
            let signal = cancel.clone();
            tokio::spawn(async move {
                tokio::time::sleep(delay).await;
                signal.cancel();
            });
        }
        let status = tokio::time::timeout(
            Duration::from_millis(500),
            record_usage(
                &path,
                &partition,
                Some(&observation),
                time(EARLY),
                Instant::now() + wait,
                &cancel,
            ),
        )
        .await
        .expect("usage cache wait should be bounded");
        assert_eq!(status, UsageCacheStatus::Unavailable);
    }
    drop(lock);
    tokio::time::sleep(Duration::from_millis(45)).await;
    assert_eq!(fs::read(path.join(SNAPSHOT)).unwrap(), before);
}
