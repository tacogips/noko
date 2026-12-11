//! Isolated server-path witness for the chunk adapters.
use crate::adapter::AdapterError;
use std::{
    sync::{Arc, OnceLock},
    time::Duration,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

pub(super) fn check() -> Result<(), AdapterError> {
    static RESULT: OnceLock<Result<(), String>> = OnceLock::new();
    RESULT
        .get_or_init(|| {
            std::thread::spawn(run)
                .join()
                .map_err(|_| "server probe panicked".to_owned())?
        })
        .clone()
        .map_err(AdapterError::Rust)
}
fn run() -> Result<(), String> {
    let root = tempfile::tempdir().map_err(|e| e.to_string())?;
    let root_path = root.path().canonicalize().map_err(|e| e.to_string())?;
    let backend = noko_plugin_s3_backend_posix::PosixBackend::open(
        &root_path,
        noko_plugin_s3_core::LayoutPolicy::SharedLocalDirectory,
        noko_plugin_s3_core::DurabilityMode::Relaxed,
    )
    .map_err(|e| e.to_string())?;
    let config: noko_plugin_s3_config::S3Config = serde_json::from_value(serde_json::json!({
        "listener":{"bindAddr":"127.0.0.1:0","developmentPlaintext":true},
        "limits":{"maxHeaderBytes":1024,"maxObjectBytes":16,"maxChunkBytes":8,"maxInFlightBytes":32,"maxConcurrentRequests":1,"maxXmlBytes":1024},
        "addressingStyles":["path"],"health":{"enabled":true},
        "backend":{"kind":"posix","rootDir":root.path(),"layoutPolicy":"sharedLocalDirectory","durabilityMode":"relaxed"}
    })).map_err(|e| e.to_string())?;
    let keys = noko_plugin_s3_app::PaginationKeyRing {
        active_key_id: "test".into(),
        keys: [("test".into(), [7; 32].into())].into_iter().collect(),
    };
    let app = Arc::new(
        noko_plugin_s3_app::Application::from_config(
            config,
            Arc::new(backend),
            Default::default(),
            keys,
            Default::default(),
        )
        .map_err(|e| e.to_string())?,
    );
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| e.to_string())?;
    runtime.block_on(async move {
        let server = noko_plugin_s3_server::S3Server::bind(app).await.map_err(|e| e.to_string())?;
        let addr = server.local_addr().map_err(|e| e.to_string())?;
        let cancel = tokio_util::sync::CancellationToken::new();
        let task = tokio::spawn(server.serve(cancel.clone()));
        let result = tokio::time::timeout(Duration::from_secs(5), async {
            for (body, expected) in [("12345678", "200"), ("123456789", "413")] {
                let mut stream = tokio::net::TcpStream::connect(addr).await.map_err(|e| e.to_string())?;
                let request = format!("GET /.well-known/s3-gateway/live HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n{:x}\r\n{}\r\n0\r\n\r\n", body.len(), body);
                stream.write_all(request.as_bytes()).await.map_err(|e| e.to_string())?;
                let mut response = Vec::new();
                stream.read_to_end(&mut response).await.map_err(|e| e.to_string())?;
                if !response.starts_with(format!("HTTP/1.1 {expected}").as_bytes()) {
                    return Err(format!("unexpected synthetic server response: {}", String::from_utf8_lossy(&response)));
                }
            }
            Ok(())
        }).await.map_err(|e| e.to_string()).and_then(|r| r);
        cancel.cancel();
        let shutdown = task.await.map_err(|e| e.to_string())?.map_err(|e| e.to_string());
        result.and(shutdown)
    })
}

#[cfg(test)]
mod tests {
    #[test]
    fn loopback_server_enforces_chunk_limit() {
        super::check().expect("synthetic server probe");
    }
}
