//! Allow independent result and artifact streams to arrive out of order.
use super::artifact_staging::{self, ArtifactKey, ArtifactStaging, Pinned};
use crate::framing::ArtifactHeader;
use std::{
    io,
    sync::{Arc, Mutex},
    time::Duration,
};

pub(super) async fn wait_for_output(
    staged: &Arc<Mutex<ArtifactStaging>>,
    key: &ArtifactKey,
    output: &ArtifactHeader,
    patch: Option<(&ArtifactKey, &ArtifactHeader)>,
) -> io::Result<Option<(Pinned, Option<Pinned>)>> {
    match tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            if let Some(result) = artifact_staging::checkout(staged, key, output, patch)? {
                return Ok(Some(result));
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    {
        Ok(result) => result,
        Err(_) => Ok(None),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn result_waits_for_patch_after_output() {
        let staged = Arc::new(Mutex::new(ArtifactStaging::default()));
        let key = ("peer".into(), 1, "task".into(), 1, 0);
        let patch_key = ("peer".into(), 1, "task".into(), 1, 1);
        let output = ArtifactHeader {
            purpose: crate::framing::ArtifactPurpose::Output,
            task_id: "task".into(),
            attempt_id: 1,
            sha256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855".into(),
            byte_len: 0,
            media_type: "text/plain".into(),
        };
        let mut patch = output.clone();
        patch.purpose = crate::framing::ArtifactPurpose::Patch;
        artifact_staging::receive(&staged, key.clone(), output.clone(), &b""[..])
            .await
            .unwrap();
        let producer = async {
            tokio::time::sleep(Duration::from_millis(30)).await;
            artifact_staging::receive(&staged, patch_key.clone(), patch.clone(), &b""[..])
                .await
                .unwrap();
        };
        let consumer = async {
            let result = wait_for_output(&staged, &key, &output, Some((&patch_key, &patch)))
                .await
                .unwrap()
                .unwrap();
            assert!(result.1.is_some());
        };
        tokio::join!(producer, consumer);
    }
    #[tokio::test]
    async fn result_waits_for_output_staged_after_rpc_arrives() {
        let staged = Arc::new(Mutex::new(ArtifactStaging::default()));
        let key = ("peer".into(), 1, "task".into(), 1, 0);
        let header = ArtifactHeader {
            purpose: crate::framing::ArtifactPurpose::Output,
            task_id: "task".into(),
            attempt_id: 1,
            sha256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855".into(),
            byte_len: 0,
            media_type: "text/plain".into(),
        };
        let producer = async {
            tokio::time::sleep(Duration::from_millis(30)).await;
            staged
                .lock()
                .unwrap()
                .insert_verified(key.clone(), header.clone(), Vec::new())
                .unwrap();
        };
        let consumer = async {
            assert!(
                wait_for_output(&staged, &key, &header, None)
                    .await
                    .unwrap()
                    .is_some()
            );
        };
        tokio::join!(producer, consumer);
    }
}
