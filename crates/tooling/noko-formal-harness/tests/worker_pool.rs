use noko_formal_harness::pool::OraclePool;
use noko_formal_harness::protocol::{OracleError, OracleReply, OracleRequest};
use serde_json::json;
use std::path::PathBuf;
use std::sync::{Arc, Barrier};
use std::time::{Duration, Instant};

fn pool(mode: &str, parameter: &str, count: usize, timeout: u64) -> OraclePool {
    OraclePool::new(
        PathBuf::from(env!("CARGO_BIN_EXE_noko-formal-fake-oracle")),
        vec![mode.into(), parameter.into()],
        count,
        Duration::from_millis(timeout),
    )
    .unwrap()
}
fn request(id: u64) -> OracleRequest {
    OracleRequest {
        id,
        module: "test".into(),
        function: "test".into(),
        args: json!({"value": id}),
    }
}

#[test]
fn recovers_after_crash() {
    let pool = pool("crash-after-n", "1", 1, 30000);
    assert!(pool.request(&request(1)).is_ok());
    assert!(pool.request(&request(2)).is_err());
    assert!(pool.request(&request(3)).is_ok());
}

#[test]
fn timeout_and_bad_id_poison_and_replace() {
    let hang_pool = pool("hang", "1", 1, 10000);
    assert!(matches!(
        hang_pool.request(&request(1)),
        Err(OracleError::Timeout)
    ));
    assert!(matches!(
        hang_pool.request(&request(2)),
        Ok(OracleReply::Ok { id: 2, .. })
    ));

    let wrong_id_pool = pool("wrong-id", "1", 1, 30000);
    assert!(matches!(
        wrong_id_pool.request(&request(1)),
        Err(OracleError::IdMismatch {
            expected: 1,
            actual: 2
        })
    ));
    assert!(matches!(
        wrong_id_pool.request(&request(2)),
        Ok(OracleReply::Ok { id: 2, .. })
    ));

    let malformed_pool = pool("malformed", "1", 1, 30000);
    assert!(malformed_pool.request(&request(1)).is_err());
    assert!(matches!(
        malformed_pool.request(&request(2)),
        Ok(OracleReply::Ok { id: 2, .. })
    ));
}

#[test]
fn concurrent_requests_respect_pool_bound() {
    let pool = Arc::new(pool("echo", "150", 1, 30000));
    let barrier = Arc::new(Barrier::new(3));
    let start = Instant::now();
    let threads: Vec<_> = (0..2)
        .map(|id| {
            let pool = Arc::clone(&pool);
            let barrier = Arc::clone(&barrier);
            std::thread::spawn(move || {
                barrier.wait();
                pool.request(&request(id)).unwrap()
            })
        })
        .collect();
    barrier.wait();
    for thread in threads {
        assert!(matches!(thread.join().unwrap(), OracleReply::Ok { .. }));
    }
    assert!(start.elapsed() >= Duration::from_millis(250));
}
