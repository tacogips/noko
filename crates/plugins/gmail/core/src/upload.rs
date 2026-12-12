//! Gmail resumable media uploads.
use super::*;

const CHUNK: usize = 256 * 1024;
const MAX_MEDIA: usize = 25 * 1024 * 1024;

impl GmailCallContext {
    /// Initiate a resumable session and upload a bounded RFC 5322 message.
    pub async fn upload_resumable(
        &self,
        path: &GmailPath,
        metadata: Value,
        media: Vec<u8>,
    ) -> Result<Value, GmailCallError> {
        if media.is_empty() || media.len() > MAX_MEDIA {
            return Err(GmailCallError::InvalidArgument);
        }
        let url = self.url(path, &[])?;
        let mut metadata = metadata;
        metadata.sort_all_objects();
        let body = serde_json::to_vec(&metadata).map_err(|_| GmailCallError::InvalidArgument)?;
        let mut request = Request::post(url.as_str())
            .header("X-Upload-Content-Type", "message/rfc822")
            .header("X-Upload-Content-Length", media.len().to_string())
            .body(Bytes::from(body))
            .map_err(|_| GmailCallError::InvalidArgument)?;
        request
            .headers_mut()
            .extend(self.headers(Some("application/json"))?);
        let response = self
            .client
            .upload_once(request, RESPONSE_LIMIT, &self.cancel)
            .await
            .map_err(|_| GmailCallError::MutationOutcomeUnknown)?;
        if !response.status.is_success() {
            return if response.status.is_server_error() {
                Err(GmailCallError::MutationOutcomeUnknown)
            } else {
                Err(GmailCallError::HttpStatus(response.status.as_u16()))
            };
        }
        let session = response
            .headers
            .get(header::LOCATION)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| Url::parse(v).ok())
            .filter(|u| {
                u.scheme() == "https"
                    && u.host_str() == Some("gmail.googleapis.com")
                    && u.port_or_known_default() == Some(443)
                    && u.username().is_empty()
                    && u.password().is_none()
                    && u.fragment().is_none()
            })
            .ok_or(GmailCallError::MutationOutcomeUnknown)?;
        let mut offset = 0usize;
        let mut stalls = 0u32;
        let mut probe = false;
        let mut dispatched_end = 0usize;
        loop {
            let end = (offset + CHUNK).min(media.len());
            let range = if probe {
                format!("bytes */{}", media.len())
            } else {
                format!("bytes {}-{}/{}", offset, end - 1, media.len())
            };
            let bytes = if probe {
                Bytes::new()
            } else {
                Bytes::copy_from_slice(&media[offset..end])
            };
            let mut request = Request::put(session.as_str())
                .header(header::CONTENT_RANGE, range)
                .body(bytes)
                .map_err(|_| GmailCallError::InvalidArgument)?;
            request
                .headers_mut()
                .extend(self.headers(Some("message/rfc822"))?);
            if !probe {
                dispatched_end = end;
            }
            let response = self
                .client
                .upload_once(request, RESPONSE_LIMIT, &self.cancel)
                .await;
            let response = match response {
                Ok(response) => response,
                Err(_) if !probe && stalls < self.max_retries.saturating_add(1) => {
                    stalls += 1;
                    probe = true;
                    continue;
                }
                Err(_) => return Err(GmailCallError::MutationOutcomeUnknown),
            };
            if response.status.is_success() {
                return if dispatched_end == media.len() {
                    decode(response).map_err(|_| GmailCallError::MutationOutcomeUnknown)
                } else {
                    Err(GmailCallError::MutationOutcomeUnknown)
                };
            }
            if response.status.as_u16() != 308 {
                return if probe || response.status.is_server_error() {
                    Err(GmailCallError::MutationOutcomeUnknown)
                } else {
                    Err(GmailCallError::HttpStatus(response.status.as_u16()))
                };
            }
            let next = match response.headers.get(header::RANGE) {
                None => 0,
                Some(value) => value
                    .to_str()
                    .ok()
                    .and_then(|v| v.strip_prefix("bytes=0-"))
                    .and_then(|v| v.parse::<usize>().ok())
                    .and_then(|n| n.checked_add(1))
                    .ok_or(GmailCallError::MutationOutcomeUnknown)?,
            };
            if next < offset
                || next > if probe { dispatched_end } else { end }
                || next >= media.len()
            {
                return Err(GmailCallError::MutationOutcomeUnknown);
            }
            if next == offset {
                stalls += 1;
                if stalls > self.max_retries.saturating_add(1) {
                    return Err(GmailCallError::MutationOutcomeUnknown);
                }
            } else {
                stalls = 0;
            }
            offset = next;
            probe = false;
        }
    }
}
