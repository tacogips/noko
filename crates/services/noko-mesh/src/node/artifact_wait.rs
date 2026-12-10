//! Allow independent result and artifact streams to arrive out of order.
use super::StagedResultArtifacts;
use std::time::Duration;
use tokio::sync::{Mutex, MutexGuard};

pub(super) async fn wait_for_output<'a>(
    staged: &'a Mutex<StagedResultArtifacts>,
    key: &(String, u64, String, u64, u8),
) -> Option<MutexGuard<'a, StagedResultArtifacts>> {
    // Output streams have no publication acknowledgement in the v2 wire
    // protocol. Give the independent artifact handler time to stage its data
    // before failing the result RPC, while remaining compatible with old peers.
    tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            let guard = staged.lock().await;
            if guard.contains_key(key) {
                return guard;
            }
            drop(guard);
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn result_waits_for_output_staged_after_rpc_arrives() {
        let staged = Mutex::new(StagedResultArtifacts::new());
        let key = ("peer".into(), 1, "task".into(), 1, 0);
        let producer = async {
            tokio::time::sleep(Duration::from_millis(30)).await;
            staged.lock().await.insert(
                key.clone(),
                (
                    crate::framing::ArtifactHeader {
                        purpose: crate::framing::ArtifactPurpose::Output,
                        task_id: "task".into(),
                        attempt_id: 1,
                        sha256: "0".repeat(64),
                        byte_len: 0,
                        media_type: "text/plain".into(),
                    },
                    Vec::new(),
                    tokio::time::Instant::now(),
                ),
            );
        };
        let consumer = async {
            assert!(wait_for_output(&staged, &key).await.is_some());
        };
        tokio::join!(producer, consumer);
    }
}
