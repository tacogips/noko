#![cfg(unix)]
#![forbid(unsafe_code)]

use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::time::Duration;

use noko_plugin_meta_trustedhead::{Request, read_frame, write_frame};
use tokio::net::UnixStream;

#[tokio::test]
async fn broker_rejects_unexpected_writer_uid() {
    let temp = tempfile::tempdir().expect("temporary directory");
    let root = temp
        .path()
        .canonicalize()
        .expect("canonical temp directory");
    let state_dir = root.join("state");
    let socket_dir = root.join("socket");
    std::fs::create_dir(&state_dir).expect("create state directory");
    std::fs::create_dir(&socket_dir).expect("create socket directory");
    std::fs::set_permissions(&state_dir, std::fs::Permissions::from_mode(0o700))
        .expect("state permissions");
    std::fs::set_permissions(&socket_dir, std::fs::Permissions::from_mode(0o750))
        .expect("socket permissions");
    let uid = std::fs::metadata(&state_dir).expect("state metadata").uid();
    let config = noko_plugin_meta_trustedhead::server::Config {
        state_dir,
        socket: socket_dir.join("head.sock"),
        writer_uid: uid.wrapping_add(1),
    };
    let socket = config.socket.clone();
    let server =
        tokio::spawn(async move { noko_plugin_meta_trustedhead::server::serve(&config).await });
    let mut stream = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            match UnixStream::connect(&socket).await {
                Ok(stream) => break stream,
                Err(_) => tokio::time::sleep(Duration::from_millis(10)).await,
            }
        }
    })
    .await
    .expect("broker socket ready");
    let request = serde_json::to_vec(&Request::ReadHead { schema: 1 }).expect("request");
    let _ = write_frame(&mut stream, &request).await;
    let result = tokio::time::timeout(Duration::from_secs(5), read_frame(&mut stream))
        .await
        .expect("broker promptly rejects peer");
    assert!(result.is_err());
    server.abort();
    assert!(server.await.expect_err("server stopped").is_cancelled());
}
