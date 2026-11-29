//! Streaming resumable upload to the fixed Meta upload host.
use bytes::Bytes;
use http::{Request, header};
use hyper::body::{Body, Frame, SizeHint};
use hyper_util::rt::TokioIo;
use std::{
    fs::File,
    io::{Read, Seek, SeekFrom},
    path::Path,
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
};
use tokio::{
    net::TcpStream,
    time::{Duration, timeout},
};
use tokio_rustls::TlsConnector;
use tokio_util::sync::CancellationToken;

struct FileBody {
    file: File,
    remaining: u64,
}
impl Body for FileBody {
    type Data = Bytes;
    type Error = std::io::Error;
    fn poll_frame(
        mut self: Pin<&mut Self>,
        _: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
        if self.remaining == 0 {
            return Poll::Ready(None);
        }
        let size = self.remaining.min(64 * 1024) as usize;
        let mut buf = vec![0; size];
        match self.file.read(&mut buf) {
            Ok(0) => {
                self.remaining = 0;
                Poll::Ready(Some(Err(std::io::Error::new(
                    std::io::ErrorKind::UnexpectedEof,
                    "upload file changed",
                ))))
            }
            Ok(n) => {
                self.remaining -= n as u64;
                buf.truncate(n);
                Poll::Ready(Some(Ok(Frame::data(Bytes::from(buf)))))
            }
            Err(e) => Poll::Ready(Some(Err(e))),
        }
    }
    fn size_hint(&self) -> SizeHint {
        SizeHint::with_exact(self.remaining)
    }
}

/// Upload a regular file from `offset`; no redirects or retries are attempted.
pub async fn upload_file(
    uri: &str,
    token: &str,
    path: &Path,
    offset: u64,
    cancel: &CancellationToken,
) -> Result<serde_json::Value, &'static str> {
    let roots = rustls::RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    upload_with_transport(
        uri,
        token,
        path,
        offset,
        cancel,
        ("rupload.facebook.com", 443),
        roots,
    )
    .await
}

async fn upload_with_transport(
    uri: &str,
    token: &str,
    path: &Path,
    offset: u64,
    cancel: &CancellationToken,
    address: (&str, u16),
    roots: rustls::RootCertStore,
) -> Result<serde_json::Value, &'static str> {
    let url = crate::validate_rupload_uri(uri)?;
    if !url.path().starts_with("/ig-api-upload/") || token.is_empty() {
        return Err("INPUT_INVALID");
    }
    let fd = rustix::fs::open(
        path,
        rustix::fs::OFlags::RDONLY | rustix::fs::OFlags::NONBLOCK | rustix::fs::OFlags::NOFOLLOW,
        rustix::fs::Mode::empty(),
    )
    .map_err(|_| "INPUT_INVALID")?;
    let mut file = File::from(fd);
    let metadata = file.metadata().map_err(|_| "INPUT_INVALID")?;
    if !metadata.is_file() || offset > metadata.len() {
        return Err("INPUT_INVALID");
    }
    file.seek(SeekFrom::Start(offset))
        .map_err(|_| "INPUT_INVALID")?;
    let request = Request::post(url.path())
        .header(header::HOST, "rupload.facebook.com")
        .header(header::AUTHORIZATION, format!("OAuth {token}"))
        .header(header::CONTENT_TYPE, "application/octet-stream")
        .header("offset", offset.to_string())
        .header("file_size", metadata.len().to_string())
        .header(
            header::CONTENT_LENGTH,
            (metadata.len() - offset).to_string(),
        )
        .body(FileBody {
            file,
            remaining: metadata.len() - offset,
        })
        .map_err(|_| "INPUT_INVALID")?;
    let operation = async {
        let stream = TcpStream::connect(address)
            .await
            .map_err(|_| "TRANSPORT_FAILED")?;
        let config = rustls::ClientConfig::builder()
            .with_root_certificates(roots)
            .with_no_client_auth();
        let name = rustls_pki_types::ServerName::try_from("rupload.facebook.com")
            .map_err(|_| "TRANSPORT_FAILED")?;
        let tls = TlsConnector::from(Arc::new(config))
            .connect(name, stream)
            .await
            .map_err(|_| "TRANSPORT_FAILED")?;
        let (mut sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(tls))
            .await
            .map_err(|_| "TRANSPORT_FAILED")?;
        let exchange = async {
            let response = sender
                .send_request(request)
                .await
                .map_err(|_| "TRANSPORT_FAILED")?;
            if !response.status().is_success() {
                return Err("TRANSPORT_FAILED");
            }
            let body = noko_httpx::read_body(response, 4 * 1024 * 1024)
                .await
                .map_err(|_| "TRANSPORT_FAILED")?;
            serde_json::from_slice(&body).map_err(|_| "DECODING_FAILED")
        };
        tokio::select! { result = exchange => result, _ = connection => Err("TRANSPORT_FAILED") }
    };
    tokio::select! { _ = cancel.cancelled() => Err("TRANSPORT_FAILED"), result = timeout(Duration::from_secs(120), operation) => result.map_err(|_| "TRANSPORT_FAILED")? }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn rejects_upload_destination_and_offset_before_network() {
        let file = tempfile::NamedTempFile::new().expect("file");
        let cancel = CancellationToken::new();
        assert!(
            upload_file(
                "https://rupload.facebook.com:443/ig-api-upload/a",
                "token",
                file.path(),
                0,
                &cancel
            )
            .await
            .is_err()
        );
        assert!(
            upload_file(
                "https://rupload.facebook.com/ig-api-upload/a",
                "token",
                file.path(),
                1,
                &cancel
            )
            .await
            .is_err()
        );
        assert!(
            upload_file(
                "https://rupload.facebook.com/other",
                "token",
                file.path(),
                0,
                &cancel
            )
            .await
            .is_err()
        );
    }
    #[tokio::test]
    async fn body_streams_remaining_bytes_in_bounded_frames() {
        use http_body_util::BodyExt;
        use std::io::Write;
        let mut tmp = tempfile::NamedTempFile::new().expect("file");
        tmp.write_all(&vec![7; 140_000]).expect("write");
        let mut file = File::open(tmp.path()).expect("open");
        file.seek(SeekFrom::Start(10)).expect("seek");
        let mut body = FileBody {
            file,
            remaining: 139_990,
        };
        let mut length = 0;
        while let Some(frame) = body.frame().await {
            let data = frame.expect("frame").into_data().expect("data");
            assert!(data.len() <= 65_536);
            length += data.len();
        }
        assert_eq!(length, 139_990);
    }
}

#[cfg(test)]
#[path = "upload_tls_test.rs"]
mod upload_tls_test;
