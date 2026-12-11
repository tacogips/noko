use super::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

fn frame(kind: u8, flags: u16, id: u32, body: &[u8]) -> Vec<u8> {
    let mut bytes = vec![0, kind];
    bytes.extend_from_slice(&flags.to_be_bytes());
    bytes.extend_from_slice(&id.to_be_bytes());
    bytes.extend_from_slice(&(body.len() as u32).to_be_bytes());
    bytes.extend_from_slice(body);
    bytes
}

fn fake_connection(
    limits: MeshLimits,
) -> (MeshConnection, tokio::io::DuplexStream, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    let canonical = std::fs::canonicalize(dir.path()).unwrap();
    let store = HandshakeStore::open(&canonical, NodeRole::Sub, "sub").unwrap();
    let (local, remote) = tokio::io::duplex(1024 * 1024);
    let conn =
        MeshConnection::from_stream(local, NodeRole::Sub, "peer".parse().unwrap(), store, limits)
            .unwrap();
    (conn, remote, dir)
}
#[tokio::test]
async fn dropping_last_handle_closes_transport() {
    let (conn, mut peer, _dir) = fake_connection(MeshLimits::default());
    let clone = conn.clone();
    drop(conn);
    let mut received = Vec::new();
    assert!(
        tokio::time::timeout(Duration::from_millis(50), peer.read_to_end(&mut received))
            .await
            .is_err()
    );
    drop(clone);
    let mut remaining = Vec::new();
    tokio::time::timeout(Duration::from_secs(2), peer.read_to_end(&mut remaining))
        .await
        .unwrap()
        .unwrap();
}
#[tokio::test]
async fn untagged_streams_are_budgeted_at_open_and_released_on_reset() {
    let limits = MeshLimits {
        max_control_streams: 1,
        max_data_streams: 1,
        ..MeshLimits::default()
    };
    let (conn, mut peer, _dir) = fake_connection(limits);
    peer.write_all(&frame(1, 1, 1, &[])).await.unwrap();
    tokio::time::timeout(Duration::from_secs(2), async {
        while conn.budget.inner.lock().unwrap().unclassified == 0 {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    assert_eq!(conn.budget.inner.lock().unwrap().unclassified, 1);
    peer.write_all(&frame(0, 8, 1, &[])).await.unwrap();
    tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            if conn.budget.inner.lock().unwrap().unclassified == 0 {
                break;
            }
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
}
#[tokio::test]
async fn untagged_streams_do_not_block_control() {
    let limits = MeshLimits {
        max_control_streams: 1,
        max_data_streams: 1,
        ..MeshLimits::default()
    };
    let (conn, mut peer, _dir) = fake_connection(limits);
    peer.write_all(&frame(1, 1, 1, &[])).await.unwrap();
    tokio::time::timeout(Duration::from_secs(2), async {
        while conn.budget.inner.lock().unwrap().unclassified != 1 {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    peer.write_all(&frame(1, 1, 3, &[])).await.unwrap();
    tokio::task::yield_now().await;
    peer.write_all(&frame(0, 0, 3, &[1])).await.unwrap();
    let (_, class, _permit) = tokio::time::timeout(Duration::from_secs(2), async {
        conn.inbound
            .lock()
            .await
            .as_mut()
            .unwrap()
            .recv()
            .await
            .unwrap()
    })
    .await
    .unwrap();
    assert_eq!(class, StreamClass::Control);
    assert_eq!(conn.budget.inner.lock().unwrap().unclassified, 0);
}
#[tokio::test]
async fn full_inbound_queue_does_not_block_driver() {
    let limits = MeshLimits {
        max_control_streams: 400,
        max_data_streams: 1,
        ..MeshLimits::default()
    };
    let (conn, mut peer, _dir) = fake_connection(limits);
    for id in (1..=601).step_by(2) {
        peer.write_all(&frame(0, 1, id, &[1])).await.unwrap();
    }
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if conn.inbound.lock().await.as_ref().unwrap().len() == 256 {
                break;
            }
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    let mut outbound = tokio::time::timeout(
        Duration::from_secs(2),
        conn.open_stream(StreamClass::Control),
    )
    .await
    .unwrap()
    .unwrap();
    outbound.write_all(b"ping").await.unwrap();
    tokio::time::timeout(Duration::from_secs(2), async {
        let mut received = Vec::new();
        let mut bytes = [0; 16384];
        loop {
            let n = peer.read(&mut bytes).await.unwrap();
            assert_ne!(n, 0);
            received.extend_from_slice(&bytes[..n]);
            if received.windows(4).any(|window| window == b"ping") {
                break;
            }
        }
    })
    .await
    .unwrap();
}
