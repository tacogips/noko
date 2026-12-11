//! Size-limited input for media upload requests.

use std::{
    io::{self, Read},
    time::Duration,
};

use noko_plugin_x_core::error::XErrorCode;
use serde_json::{Value, json};
use url::Url;

/// Default upload limit: 512 MiB.
pub const DEFAULT_UPLOAD_LIMIT: u64 = 512 * 1024 * 1024;

/// Reads an upload after rejecting an advertised size over the configured limit.
/// A bounded read also rejects a source that grows beyond its advertised size.
pub fn read_bounded<R: Read>(reader: R, advertised_size: u64, limit: u64) -> io::Result<Vec<u8>> {
    if advertised_size > limit {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "upload exceeds size limit",
        ));
    }
    let mut bytes = Vec::new();
    reader
        .take(limit.saturating_add(1))
        .read_to_end(&mut bytes)?;
    if u64::try_from(bytes.len()).unwrap_or(u64::MAX) > limit {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "upload exceeds size limit",
        ));
    }
    Ok(bytes)
}

/// Provider operations required for a chunked media upload.
///
/// The returned futures are not required to be `Send`.
#[allow(async_fn_in_trait)]
pub trait UploadTransport {
    /// Maximum provider-requested delay between status polls, in seconds.
    fn max_poll_delay_secs(&self) -> u64 {
        MAX_POLL_DELAY_SECS
    }

    async fn init(&mut self, total_bytes: u64, media_type: &str) -> Result<String, XErrorCode>;
    async fn append(
        &mut self,
        media_id: &str,
        segment: u32,
        bytes: &[u8],
    ) -> Result<(), XErrorCode>;
    async fn finalize(&mut self, media_id: &str) -> Result<ProcessingStatus, XErrorCode>;
    async fn status(&mut self, media_id: &str) -> Result<ProcessingStatus, XErrorCode>;
}

/// The provider's processing state.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum ProcessingStatus {
    Pending { check_after_secs: u64 },
    Succeeded,
    Failed,
}

#[cfg(test)]
pub(crate) const STAGE_COMMANDS: [&str; 3] = ["INIT", "APPEND", "FINALIZE"];

pub const MAX_SEGMENT_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_STATUS_POLLS: usize = 10;
pub const MAX_POLL_DELAY_SECS: u64 = 5;

/// Upload a known-length source and wait for provider processing to complete.
pub async fn upload_chunked<R: Read, T: UploadTransport>(
    mut reader: R,
    transport: &mut T,
    total_bytes: u64,
    media_type: &str,
    limit: u64,
    segment_bytes: usize,
) -> Result<String, XErrorCode> {
    if total_bytes == 0
        || total_bytes > limit
        || media_type.trim().is_empty()
        || segment_bytes == 0
        || segment_bytes > MAX_SEGMENT_BYTES
    {
        return Err(XErrorCode::ValidationError);
    }
    let media_id = transport.init(total_bytes, media_type).await?;
    if media_id.is_empty() {
        return Err(XErrorCode::UpstreamFailure);
    }
    let mut remaining = total_bytes;
    let mut segment = 0_u32;
    let mut buffer = vec![0_u8; segment_bytes];
    while remaining > 0 {
        let take = usize::try_from(remaining.min(segment_bytes as u64))
            .map_err(|_| XErrorCode::ValidationError)?;
        reader
            .read_exact(&mut buffer[..take])
            .map_err(|_| XErrorCode::ValidationError)?;
        transport
            .append(&media_id, segment, &buffer[..take])
            .await?;
        remaining -= take as u64;
        if remaining > 0 {
            segment = segment.checked_add(1).ok_or(XErrorCode::ValidationError)?;
        }
    }
    let mut extra = [0_u8; 1];
    if reader
        .read(&mut extra)
        .map_err(|_| XErrorCode::ValidationError)?
        != 0
    {
        return Err(XErrorCode::ValidationError);
    }
    let mut state = transport.finalize(&media_id).await?;
    for _ in 0..MAX_STATUS_POLLS {
        match state {
            ProcessingStatus::Succeeded => return Ok(media_id),
            ProcessingStatus::Failed => return Err(XErrorCode::UpstreamFailure),
            ProcessingStatus::Pending { check_after_secs } => {
                tokio::time::sleep(Duration::from_secs(
                    check_after_secs.clamp(1, transport.max_poll_delay_secs().max(1)),
                ))
                .await;
                state = transport.status(&media_id).await?;
            }
        }
    }
    if state == ProcessingStatus::Succeeded {
        Ok(media_id)
    } else {
        Err(XErrorCode::UpstreamFailure)
    }
}

fn processing(value: &Value) -> Result<ProcessingStatus, XErrorCode> {
    let Some(info) = value
        .pointer("/data/processing_info")
        .or_else(|| value.get("processing_info"))
    else {
        return Ok(ProcessingStatus::Succeeded);
    };
    match info.get("state").and_then(Value::as_str) {
        Some("succeeded") => Ok(ProcessingStatus::Succeeded),
        Some("pending" | "in_progress") => Ok(ProcessingStatus::Pending {
            check_after_secs: info
                .get("check_after_secs")
                .and_then(Value::as_u64)
                .unwrap_or(1),
        }),
        _ => Ok(ProcessingStatus::Failed),
    }
}

/// V2 bearer or OAuth1 upload transport.
pub(crate) struct V2Transport<'a> {
    pub base: &'a Url,
    pub token: &'a str,
    pub credentials: Option<&'a crate::oauth1::Credentials>,
    pub timeout: Duration,
    pub category: &'a str,
    pub mime: &'a str,
    pub max_poll_delay_secs: u64,
}
impl UploadTransport for V2Transport<'_> {
    fn max_poll_delay_secs(&self) -> u64 {
        self.max_poll_delay_secs
    }

    async fn init(&mut self, size: u64, mime: &str) -> Result<String, XErrorCode> {
        let data =
            json!({"media_type": mime, "total_bytes": size, "media_category": self.category});
        let response = crate::attachments::json_request(
            self.base,
            self.token,
            self.credentials,
            self.timeout,
            "POST",
            "/2/media/upload/initialize",
            Some(&data),
        )
        .await?;
        response
            .pointer("/data/id")
            .or_else(|| response.pointer("/data/media_id"))
            .or_else(|| response.get("media_id"))
            .and_then(crate::attachments::provider_id)
            .ok_or(XErrorCode::UpstreamFailure)
    }
    async fn append(&mut self, id: &str, segment: u32, bytes: &[u8]) -> Result<(), XErrorCode> {
        let boundary = format!("noko-{}", uuid::Uuid::new_v4().simple());
        if bytes
            .windows(boundary.len())
            .any(|v| v == boundary.as_bytes())
        {
            return Err(XErrorCode::ValidationError);
        }
        let mut body = format!("--{boundary}\r\nContent-Disposition: form-data; name=\"segment_index\"\r\n\r\n{segment}\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"media\"; filename=\"media\"\r\nContent-Type: {}\r\n\r\n", self.mime).into_bytes();
        body.extend_from_slice(bytes);
        body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
        crate::attachments::request(
            self.base,
            self.token,
            self.credentials,
            self.timeout,
            "POST",
            &format!("/2/media/upload/{id}/append"),
            (
                body,
                Some(&format!("multipart/form-data; boundary={boundary}")),
            ),
        )
        .await?;
        Ok(())
    }
    async fn finalize(&mut self, id: &str) -> Result<ProcessingStatus, XErrorCode> {
        processing(
            &crate::attachments::json_request(
                self.base,
                self.token,
                self.credentials,
                self.timeout,
                "POST",
                &format!("/2/media/upload/{id}/finalize"),
                None,
            )
            .await?,
        )
    }
    async fn status(&mut self, id: &str) -> Result<ProcessingStatus, XErrorCode> {
        processing(
            &crate::attachments::json_request(
                self.base,
                self.token,
                self.credentials,
                self.timeout,
                "GET",
                &format!("/2/media/upload?media_id={id}"),
                None,
            )
            .await?,
        )
    }
}

/// Legacy OAuth1 upload transport.
pub(crate) struct LegacyTransport<'a> {
    pub base: &'a str,
    pub credentials: &'a crate::oauth1::Credentials,
    pub timeout: Duration,
    pub category: &'a str,
    pub mime: &'a str,
}
impl UploadTransport for LegacyTransport<'_> {
    async fn init(&mut self, size: u64, mime: &str) -> Result<String, XErrorCode> {
        let size = size.to_string();
        let form = [
            ("command", "INIT"),
            ("total_bytes", size.as_str()),
            ("media_type", mime),
            ("media_category", self.category),
        ];
        let response = crate::oauth1::request(
            self.base,
            self.credentials,
            self.timeout,
            "POST",
            "/1.1/media/upload.json",
            (&[], &form),
            (
                Some("application/x-www-form-urlencoded"),
                noko_plugin_x_core::auth::encode_request_query(&form).into_bytes(),
            ),
        )
        .await?;
        response
            .get("media_id_string")
            .or_else(|| response.get("media_id"))
            .and_then(crate::attachments::provider_id)
            .ok_or(XErrorCode::UpstreamFailure)
    }
    async fn append(&mut self, id: &str, segment: u32, bytes: &[u8]) -> Result<(), XErrorCode> {
        let boundary = format!("noko-{}", uuid::Uuid::new_v4().simple());
        if bytes
            .windows(boundary.len())
            .any(|v| v == boundary.as_bytes())
        {
            return Err(XErrorCode::ValidationError);
        }
        let mut body = format!("--{boundary}\r\nContent-Disposition: form-data; name=\"command\"\r\n\r\nAPPEND\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"media_id\"\r\n\r\n{id}\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"segment_index\"\r\n\r\n{segment}\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"media\"; filename=\"media\"\r\nContent-Type: {}\r\n\r\n", self.mime).into_bytes();
        body.extend_from_slice(bytes);
        body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
        crate::oauth1::request(
            self.base,
            self.credentials,
            self.timeout,
            "POST",
            "/1.1/media/upload.json",
            (&[], &[]),
            (
                Some(&format!("multipart/form-data; boundary={boundary}")),
                body,
            ),
        )
        .await?;
        Ok(())
    }
    async fn finalize(&mut self, id: &str) -> Result<ProcessingStatus, XErrorCode> {
        let form = [("command", "FINALIZE"), ("media_id", id)];
        processing(
            &crate::oauth1::request(
                self.base,
                self.credentials,
                self.timeout,
                "POST",
                "/1.1/media/upload.json",
                (&[], &form),
                (
                    Some("application/x-www-form-urlencoded"),
                    noko_plugin_x_core::auth::encode_request_query(&form).into_bytes(),
                ),
            )
            .await?,
        )
    }
    async fn status(&mut self, id: &str) -> Result<ProcessingStatus, XErrorCode> {
        let query = [("command", "STATUS"), ("media_id", id)];
        processing(
            &crate::oauth1::request(
                self.base,
                self.credentials,
                self.timeout,
                "GET",
                "/1.1/media/upload.json",
                (&query, &[]),
                (None, vec![]),
            )
            .await?,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::{DEFAULT_UPLOAD_LIMIT, read_bounded};
    use std::io::{self, Read};

    struct MustNotRead;
    impl Read for MustNotRead {
        fn read(&mut self, _: &mut [u8]) -> io::Result<usize> {
            panic!("oversized source was read")
        }
    }

    #[test]
    fn rejects_oversize_before_reading() {
        assert!(read_bounded(MustNotRead, DEFAULT_UPLOAD_LIMIT + 1, DEFAULT_UPLOAD_LIMIT).is_err());
    }

    #[test]
    fn caps_growth_and_accepts_boundary() {
        assert!(read_bounded(&b"12345"[..], 3, 4).is_err());
        assert_eq!(read_bounded(&b"1234"[..], 4, 4).unwrap(), b"1234");
    }
}
