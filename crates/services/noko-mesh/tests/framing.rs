use std::time::Duration;

use noko_mesh::framing::{
    ArtifactHeader, ArtifactPurpose, MeshLimits, read_frame, recv_artifact, send_artifact,
    write_frame,
};
use tokio::io::{AsyncWriteExt, duplex};
use tokio::time::Instant;

fn deadline() -> Instant {
    Instant::now() + Duration::from_secs(2)
}
fn header(len: u64, digest: &str) -> ArtifactHeader {
    ArtifactHeader {
        purpose: ArtifactPurpose::Output,
        task_id: "task".into(),
        attempt_id: 1,
        sha256: digest.into(),
        byte_len: len,
        media_type: "application/octet-stream".into(),
    }
}

#[tokio::test]
async fn frame_cap_checked_before_allocation() {
    let (mut tx, mut rx) = duplex(4);
    tx.write_all(&u32::MAX.to_be_bytes()).await.unwrap();
    let start = Instant::now();
    let error = tokio::time::timeout(
        Duration::from_secs(2),
        read_frame(
            &mut rx,
            &MeshLimits::default(),
            start + Duration::from_secs(30),
        ),
    )
    .await
    .expect("oversized header must be rejected promptly")
    .unwrap_err();
    assert_eq!(error.kind(), std::io::ErrorKind::InvalidData);
}

#[tokio::test]
async fn zero_length_frame_rejected() {
    let (mut tx, mut rx) = duplex(4);
    tx.write_all(&0u32.to_be_bytes()).await.unwrap();
    assert_eq!(
        read_frame(&mut rx, &MeshLimits::default(), deadline())
            .await
            .unwrap_err()
            .kind(),
        std::io::ErrorKind::InvalidData
    );
}

#[tokio::test]
async fn frames_roundtrip() {
    let (mut tx, mut rx) = duplex(32);
    write_frame(&mut tx, b"hello", deadline()).await.unwrap();
    assert_eq!(
        read_frame(&mut rx, &MeshLimits::default(), deadline())
            .await
            .unwrap(),
        b"hello"
    );
}

async fn receive(bytes: &[u8], header: &ArtifactHeader) -> std::io::Result<()> {
    let (mut tx, mut rx) = duplex(128);
    tx.write_all(bytes).await.unwrap();
    tx.shutdown().await.unwrap();
    let dir = tempfile::tempdir().unwrap();
    let root = noko_fsafe::Root::open(dir.path(), false, None).unwrap();
    let result = recv_artifact(&mut rx, header, &root, "artifact", &MeshLimits::default()).await;
    assert!(std::fs::read_dir(dir.path()).unwrap().all(|entry| {
        !entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with(".noko-artifact-")
    }));
    result
}

#[tokio::test]
async fn artifact_digest_mismatch_detected() {
    assert_eq!(
        receive(b"abc", &header(3, &"0".repeat(64)))
            .await
            .unwrap_err()
            .kind(),
        std::io::ErrorKind::InvalidData
    );
}

#[tokio::test]
async fn send_rejects_invalid_digests_before_writing() {
    let valid = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    for digest in ["0".repeat(64), valid[..63].to_owned()] {
        let mut source = std::io::Cursor::new(&b"abc"[..]);
        let mut output = Vec::new();
        let error = send_artifact(
            &mut source,
            &header(3, &digest),
            &mut output,
            &MeshLimits::default(),
        )
        .await
        .unwrap_err();
        assert_eq!(error.kind(), std::io::ErrorKind::InvalidData);
        assert!(output.is_empty());
    }
}

#[tokio::test]
async fn artifact_roundtrip() {
    let bytes = b"abc";
    let header = header(
        3,
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    );
    let limits = MeshLimits::default();
    let (mut tx, mut rx) = duplex(2);
    let mut source = std::io::Cursor::new(&bytes[..]);
    let dir = tempfile::tempdir().unwrap();
    let root = noko_fsafe::Root::open(dir.path(), false, None).unwrap();
    let (sent, received) = tokio::join!(
        send_artifact(&mut source, &header, &mut tx, &limits),
        recv_artifact(&mut rx, &header, &root, "artifact", &limits),
    );
    sent.unwrap();
    received.unwrap();
    assert_eq!(std::fs::read(dir.path().join("artifact")).unwrap(), bytes);
}

#[tokio::test]
async fn artifact_length_overrun_rejected() {
    let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    assert_eq!(
        receive(b"abcd", &header(3, digest))
            .await
            .unwrap_err()
            .kind(),
        std::io::ErrorKind::InvalidData
    );
    let mut h = header(3, digest);
    h.byte_len = MeshLimits::default().max_artifact_bytes + 1;
    assert_eq!(
        receive(b"", &h).await.unwrap_err().kind(),
        std::io::ErrorKind::InvalidData
    );
}

#[tokio::test]
async fn artifact_early_eof_rejected() {
    assert_eq!(
        receive(b"ab", &header(3, &"0".repeat(64)))
            .await
            .unwrap_err()
            .kind(),
        std::io::ErrorKind::UnexpectedEof
    );
}

#[tokio::test]
async fn bundle_limit_is_enforced() {
    let mut h = header(MeshLimits::default().max_bundle_bytes + 1, &"0".repeat(64));
    h.purpose = ArtifactPurpose::Bundle;
    assert_eq!(
        receive(b"", &h).await.unwrap_err().kind(),
        std::io::ErrorKind::InvalidData
    );
}

#[tokio::test]
async fn malformed_digest_is_rejected_before_reading_body() {
    let (mut tx, mut rx) = duplex(1);
    let dir = tempfile::tempdir().unwrap();
    let root = noko_fsafe::Root::open(dir.path(), false, None).unwrap();
    let result = tokio::time::timeout(
        Duration::from_millis(200),
        recv_artifact(
            &mut rx,
            &header(1, "bad"),
            &root,
            "artifact",
            &MeshLimits::default(),
        ),
    )
    .await
    .expect("digest should be checked before reading");
    assert_eq!(result.unwrap_err().kind(), std::io::ErrorKind::InvalidData);
    tx.shutdown().await.unwrap();
}

#[tokio::test]
async fn send_accepts_uppercase_digest() {
    let digest = "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD";
    let mut source = std::io::Cursor::new(&b"abc"[..]);
    let mut output = Vec::new();
    send_artifact(
        &mut source,
        &header(3, digest),
        &mut output,
        &MeshLimits::default(),
    )
    .await
    .unwrap();
    assert_eq!(output, b"abc");
}
