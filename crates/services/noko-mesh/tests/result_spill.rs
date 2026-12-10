use std::{io, sync::Mutex};

use noko_mesh::{
    db,
    delegate_sub::{SubOutboxTransport, SubTaskStore, flush_sub_outbox},
    framing::{ArtifactHeader, ArtifactPurpose},
    identity::BoxFuture,
    outbox::{EnqueueOutcome, Entry, Outbox, OutboxKey, OutboxOp},
    rpc::{DelegateAck, DelegatedReceipt, EscalateResult, ResultAck, ResultParams},
};

struct Delivery {
    online: bool,
    delivered: Mutex<Vec<String>>,
}

impl SubOutboxTransport for Delivery {
    fn escalate<'a>(&'a self, _: &'a Entry) -> BoxFuture<'a, io::Result<EscalateResult>> {
        Box::pin(async { Err(io::Error::other("unexpected escalation")) })
    }

    fn result<'a>(&'a self, entry: &'a Entry) -> BoxFuture<'a, io::Result<ResultAck>> {
        Box::pin(async move {
            if !self.online {
                return Err(io::Error::other("offline"));
            }
            self.delivered
                .lock()
                .unwrap()
                .push(entry.key.task_id.clone());
            Ok(ResultAck::Committed)
        })
    }
}

fn result_entry(task: &str) -> Entry {
    let payload = ResultParams {
        task_id: task.into(),
        attempt_id: 1,
        receipt: DelegatedReceipt {
            status: "Completed".into(),
            exit_code: Some(0),
            steps_completed: 1,
            artifact_count: 0,
        },
        output: ArtifactHeader {
            purpose: ArtifactPurpose::Output,
            task_id: task.into(),
            attempt_id: 1,
            sha256: "0".repeat(64),
            byte_len: 0,
            media_type: "text/plain".into(),
        },
        patch: None,
        epoch: 1,
    };
    Entry::new(
        OutboxKey {
            target_env: "main".into(),
            task_id: task.into(),
            attempt_id: "1".into(),
            op: OutboxOp::DroneResult,
            request_id: String::new(),
        },
        serde_json::to_string(&payload).unwrap(),
        0,
    )
}

#[tokio::test]
async fn spilled_results_drain_once_after_reconnect() {
    const CAPACITY: usize = 1;
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/mesh.sqlite");
    let open = || db::open(&path, &noko_clock::SystemClock).unwrap();
    let mut store = SubTaskStore::new(open()).unwrap();
    let mut queue = Outbox::new(open(), CAPACITY).unwrap();
    for task in ["a", "b", "c"] {
        assert_eq!(store.admit(task, 1, 3).unwrap(), DelegateAck::Accepted);
    }
    for task in ["a", "b", "c"] {
        assert_eq!(
            store.stage_result(&result_entry(task), CAPACITY).unwrap(),
            EnqueueOutcome::Enqueued
        );
    }
    let inspect = open();
    let counts = || -> (i64, i64) {
        inspect
            .connection()
            .query_row(
                "SELECT (SELECT COUNT(*) FROM outbox), (SELECT COUNT(*) FROM sub_result_spill)",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap()
    };
    assert_eq!(counts(), (1, 2));
    let offline = Delivery {
        online: false,
        delivered: Mutex::new(Vec::new()),
    };
    assert_eq!(
        flush_sub_outbox(&mut queue, &offline, "main", 0, 10)
            .await
            .unwrap(),
        0
    );
    assert_eq!(counts(), (1, 2));
    drop(queue);
    let mut queue = Outbox::new(open(), CAPACITY).unwrap();
    let online = Delivery {
        online: true,
        delivered: Mutex::new(Vec::new()),
    };
    for expected_spill in [2, 1, 0] {
        assert_eq!(
            flush_sub_outbox(&mut queue, &online, "main", 10_000, 10)
                .await
                .unwrap(),
            1
        );
        let (queued, spilled) = counts();
        assert!(queued <= CAPACITY as i64);
        assert_eq!(spilled, expected_spill);
    }
    assert_eq!(
        flush_sub_outbox(&mut queue, &online, "main", 10_000, 10)
            .await
            .unwrap(),
        0
    );
    assert_eq!(counts(), (0, 0));
    let mut delivered = online.delivered.lock().unwrap().clone();
    delivered.sort();
    assert_eq!(delivered, ["a", "b", "c"]);
}
