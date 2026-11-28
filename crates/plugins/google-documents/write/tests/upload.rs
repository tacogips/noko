use std::{collections::VecDeque, future::Future, pin::Pin};

use noko_plugin_gdocs_write::upload::{
    CHUNK_SIZE, TransportError, UploadError, UploadResponse, UploadTransport, resumable_upload,
};
use url::Url;

struct Script {
    responses: VecDeque<Result<UploadResponse, TransportError>>,
    offsets: Vec<usize>,
}

impl UploadTransport for Script {
    fn send_chunk<'a>(
        &'a mut self,
        _: &'a Url,
        offset: usize,
        _: usize,
        _: &'a [u8],
    ) -> Pin<Box<dyn Future<Output = Result<UploadResponse, TransportError>> + Send + 'a>> {
        self.offsets.push(offset);
        let result = self.responses.pop_front().unwrap_or(Err(TransportError));
        Box::pin(async move { result })
    }
}

fn response(
    status: u16,
    range: Option<&str>,
    location: Option<&str>,
) -> Result<UploadResponse, TransportError> {
    Ok(UploadResponse {
        status,
        range: range.map(str::to_owned),
        location: location.map(str::to_owned),
    })
}

async fn run(
    responses: Vec<Result<UploadResponse, TransportError>>,
    size: usize,
) -> (Result<(), UploadError>, Vec<usize>) {
    let mut script = Script {
        responses: responses.into(),
        offsets: vec![],
    };
    let result = resumable_upload(
        &mut script,
        "https://upload.googleapis.com/session",
        &vec![0; size],
    )
    .await;
    (result, script.offsets)
}

#[tokio::test]
async fn stalls_at_zero_stop_after_three_retries() {
    let (result, offsets) = run(vec![response(308, None, None); 4], CHUNK_SIZE + 1).await;
    assert_eq!(result, Err(UploadError::ProviderError));
    assert_eq!(offsets, [0, 0, 0, 0]);
}

#[tokio::test]
async fn progress_and_zero_progress_are_acknowledged() {
    let (result, offsets) = run(
        vec![
            response(308, Some("bytes=0-9"), None),
            response(308, Some("bytes=0-9"), None),
            response(200, None, None),
        ],
        20,
    )
    .await;
    assert_eq!(result, Ok(()));
    assert_eq!(offsets, [0, 10, 10]);
}

#[tokio::test]
async fn malformed_ranges_and_invalid_locations_stop_without_retry() {
    for (range, location) in [
        (Some("bytes=0-20"), None),
        (Some("bytes=0-1 "), None),
        (None, Some("https://upload.googleapis.com:443/x")),
        (None, Some("https://evil.example/x")),
    ] {
        let (result, offsets) = run(vec![response(308, range, location)], 20).await;
        assert_eq!(result, Err(UploadError::ProviderError));
        assert_eq!(offsets, [0]);
    }
}

#[tokio::test]
async fn uncertain_results_are_terminal() {
    for reply in [
        response(200, None, None),
        response(302, None, None),
        response(500, None, None),
        Err(TransportError),
    ] {
        let (result, offsets) = run(vec![reply], CHUNK_SIZE + 1).await;
        assert_eq!(result, Err(UploadError::OutcomeUnknown));
        assert_eq!(offsets, [0]);
    }
}

#[tokio::test]
async fn absent_range_after_progress_is_terminal() {
    let (result, offsets) = run(
        vec![
            response(308, Some("bytes=0-9"), None),
            response(308, None, None),
        ],
        20,
    )
    .await;
    assert_eq!(result, Err(UploadError::ProviderError));
    assert_eq!(offsets, [0, 10]);
}

#[tokio::test]
async fn regression_and_overshoot_never_resend() {
    for range in ["bytes=0-4", "bytes=0-262154"] {
        let (result, offsets) = run(
            vec![
                response(308, Some("bytes=0-9"), None),
                response(308, Some(range), None),
            ],
            CHUNK_SIZE + 100,
        )
        .await;
        assert_eq!(result, Err(UploadError::ProviderError));
        assert_eq!(offsets, [0, 10]);
    }
}

#[tokio::test]
async fn forward_progress_resets_stall_budget() {
    let (result, offsets) = run(
        vec![
            response(308, None, None),
            response(308, None, None),
            response(308, None, None),
            response(308, Some("bytes=0-9"), None),
            response(308, Some("bytes=0-9"), None),
            response(308, Some("bytes=0-9"), None),
            response(308, Some("bytes=0-9"), None),
            response(200, None, None),
        ],
        20,
    )
    .await;
    assert_eq!(result, Ok(()));
    assert_eq!(offsets, [0, 0, 0, 0, 10, 10, 10, 10]);
}

#[tokio::test]
async fn invalid_initial_session_is_not_dispatched() {
    for url in [
        "http://upload.googleapis.com/x",
        "https://user@upload.googleapis.com/x",
        "https://upload.googleapis.com:443/x",
        "https://upload.googleapis.com/x#fragment",
    ] {
        let mut script = Script {
            responses: vec![response(200, None, None)].into(),
            offsets: vec![],
        };
        assert_eq!(
            resumable_upload(&mut script, url, &[1]).await,
            Err(UploadError::ProviderError)
        );
        assert!(script.offsets.is_empty());
    }
}
