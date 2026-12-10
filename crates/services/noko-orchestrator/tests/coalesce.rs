use noko_orchestrator::{
    coalesce::{Alert, AlertCoalescer, AlertKind},
    ids::DroneId,
};
use std::time::Duration;
use tokio::sync::mpsc;

fn alert(id: u128, kind: AlertKind) -> Alert {
    let uuid = uuid::Uuid::from_u128(
        (id & !(0xf000_u128 << 64)) | (0x7000_u128 << 64) | (0x8000_u128 << 48),
    );
    Alert {
        drone_id: DroneId::try_from(uuid).unwrap(),
        kind,
    }
}

fn setup() -> (mpsc::Sender<Alert>, mpsc::Receiver<Vec<Alert>>) {
    let (send, receive) = mpsc::channel(128);
    let (out, batches) = mpsc::channel(128);
    tokio::spawn(async move { AlertCoalescer::default().run(receive, out).await });
    (send, batches)
}

#[tokio::test(start_paused = true)]
async fn burst_within_window_batched() {
    let (send, mut batches) = setup();
    send.send(alert(1, AlertKind::QuestionRequested))
        .await
        .unwrap();
    tokio::task::yield_now().await;
    tokio::time::advance(Duration::from_secs(4)).await;
    send.send(alert(2, AlertKind::HardTimeout)).await.unwrap();
    tokio::task::yield_now().await;
    assert!(batches.try_recv().is_err());
    tokio::time::advance(Duration::from_secs(1)).await;
    assert_eq!(batches.recv().await.unwrap().len(), 2);
}

#[tokio::test(start_paused = true)]
async fn priority_ordering_in_batch() {
    let (send, mut batches) = setup();
    let expected = [
        AlertKind::PermissionRequested,
        AlertKind::QuestionRequested,
        AlertKind::StallExhausted,
        AlertKind::HardTimeout,
        AlertKind::QuotaExhausted,
        AlertKind::NodeDisconnected,
    ];
    for kind in expected.into_iter().rev() {
        send.send(alert(2, kind)).await.unwrap();
    }
    send.send(alert(1, AlertKind::PermissionRequested))
        .await
        .unwrap();
    drop(send);
    let batch = batches.recv().await.unwrap();
    assert_eq!(batch[0], alert(1, AlertKind::PermissionRequested));
    assert_eq!(batch[1], alert(2, AlertKind::PermissionRequested));
    assert_eq!(
        batch[1..].iter().map(|a| a.kind).collect::<Vec<_>>(),
        expected
    );
}

#[tokio::test(start_paused = true)]
async fn separate_windows_not_merged() {
    let (send, mut batches) = setup();
    send.send(alert(1, AlertKind::HardTimeout)).await.unwrap();
    tokio::task::yield_now().await;
    tokio::time::advance(Duration::from_secs(5)).await;
    assert_eq!(batches.recv().await.unwrap().len(), 1);
    send.send(alert(2, AlertKind::QuestionRequested))
        .await
        .unwrap();
    tokio::task::yield_now().await;
    tokio::time::advance(Duration::from_secs(5)).await;
    assert_eq!(
        batches.recv().await.unwrap(),
        vec![alert(2, AlertKind::QuestionRequested)]
    );
}

#[tokio::test(start_paused = true)]
async fn batch_cap_enforced() {
    let (send, mut batches) = setup();
    for id in 1..=101 {
        send.send(alert(id, AlertKind::HardTimeout)).await.unwrap();
    }
    drop(send);
    assert_eq!(batches.recv().await.unwrap().len(), 50);
    assert_eq!(batches.recv().await.unwrap().len(), 50);
    assert_eq!(batches.recv().await.unwrap().len(), 1);
    assert!(batches.recv().await.is_none());
}

#[tokio::test(start_paused = true)]
async fn backpressure_preserves_window_boundaries() {
    let (send, receive) = mpsc::channel(8);
    let (output, mut batches) = mpsc::channel(1);
    tokio::spawn(async move { AlertCoalescer::default().run(receive, output).await });
    for id in 1..=3 {
        send.send(alert(id, AlertKind::HardTimeout)).await.unwrap();
        tokio::task::yield_now().await;
        tokio::time::advance(Duration::from_secs(5)).await;
        tokio::task::yield_now().await;
    }
    drop(send);
    for id in 1..=3 {
        assert_eq!(
            batches.recv().await.unwrap(),
            vec![alert(id, AlertKind::HardTimeout)]
        );
    }
}
