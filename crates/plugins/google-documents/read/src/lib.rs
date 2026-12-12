#![forbid(unsafe_code)]
//! Read-only Google Docs, Sheets and Drive request construction and transport.

use bytes::Bytes;
use http::{Method, Request, StatusCode, header};
use noko_httpx::{HttpDoer, read_body};
use serde_json::Value;
use thiserror::Error;
use tokio_util::sync::CancellationToken;
use url::Url;
use zeroize::Zeroizing;

/// A read operation. POST variants are Google read-only search endpoints.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ReadOperation {
    DocumentGet,
    SpreadsheetGet,
    SpreadsheetGetByDataFilter,
    ValuesGet,
    ValuesBatchGet,
    ValuesBatchGetByDataFilter,
    DeveloperMetadataGet,
    DeveloperMetadataSearch,
    AboutGet,
    FilesGet,
    FilesList,
    FilesDownload,
    FilesExport,
    ChangesGetStartPageToken,
    ChangesList,
    DrivesGet,
    DrivesList,
    PermissionsGet,
    PermissionsList,
    RevisionsGet,
    RevisionsList,
    RevisionsDownload,
    CommentsGet,
    CommentsList,
    RepliesGet,
    RepliesList,
}

#[derive(Debug, Error)]
pub enum ReadError {
    #[error("invalid read request")]
    InvalidRequest,
    #[error("page limit must be between 1 and 100")]
    InvalidPageLimit,
    #[error("response exceeded its byte limit or could not be read")]
    ResponseBody,
    #[error("read request failed")]
    Transport,
    #[error("provider returned HTTP {0}")]
    Provider(StatusCode),
}

/// Maximum number of pages to retrieve when page-all is selected.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PageLimit(u8);
impl PageLimit {
    pub fn new(value: u8) -> Result<Self, ReadError> {
        if (1..=100).contains(&value) {
            Ok(Self(value))
        } else {
            Err(ReadError::InvalidPageLimit)
        }
    }
    #[must_use]
    pub const fn get(self) -> u8 {
        self.0
    }
}
impl Default for PageLimit {
    fn default() -> Self {
        Self(10)
    }
}

impl ReadOperation {
    /// Build a fixed-host request, escaping each resource identifier as a single path segment.
    /// `ids` are ordered from parent to child; optional query pairs are encoded by `Url`.
    pub fn request(
        self,
        ids: &[&str],
        query: &[(&str, &str)],
        body: Option<&Value>,
    ) -> Result<(Method, Url, Bytes), ReadError> {
        use ReadOperation::*;
        let (host, prefix, suffix, count, post) = match self {
            DocumentGet => ("docs.googleapis.com", "v1/documents", "", 1, false),
            SpreadsheetGet => ("sheets.googleapis.com", "v4/spreadsheets", "", 1, false),
            SpreadsheetGetByDataFilter => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                ":getByDataFilter",
                1,
                true,
            ),
            ValuesGet => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                "values",
                2,
                false,
            ),
            ValuesBatchGet => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                "values:batchGet",
                1,
                false,
            ),
            ValuesBatchGetByDataFilter => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                "values:batchGetByDataFilter",
                1,
                true,
            ),
            DeveloperMetadataGet => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                "developerMetadata",
                2,
                false,
            ),
            DeveloperMetadataSearch => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                "developerMetadata:search",
                1,
                true,
            ),
            AboutGet => ("www.googleapis.com", "drive/v3/about", "", 0, false),
            FilesGet | FilesDownload => ("www.googleapis.com", "drive/v3/files", "", 1, false),
            FilesList => ("www.googleapis.com", "drive/v3/files", "", 0, false),
            FilesExport => ("www.googleapis.com", "drive/v3/files", "export", 1, false),
            ChangesGetStartPageToken => (
                "www.googleapis.com",
                "drive/v3/changes/startPageToken",
                "",
                0,
                false,
            ),
            ChangesList => ("www.googleapis.com", "drive/v3/changes", "", 0, false),
            DrivesGet => ("www.googleapis.com", "drive/v3/drives", "", 1, false),
            DrivesList => ("www.googleapis.com", "drive/v3/drives", "", 0, false),
            PermissionsGet => (
                "www.googleapis.com",
                "drive/v3/files",
                "permissions",
                2,
                false,
            ),
            PermissionsList => (
                "www.googleapis.com",
                "drive/v3/files",
                "permissions",
                1,
                false,
            ),
            RevisionsGet | RevisionsDownload => (
                "www.googleapis.com",
                "drive/v3/files",
                "revisions",
                2,
                false,
            ),
            RevisionsList => (
                "www.googleapis.com",
                "drive/v3/files",
                "revisions",
                1,
                false,
            ),
            CommentsGet => ("www.googleapis.com", "drive/v3/files", "comments", 2, false),
            CommentsList => ("www.googleapis.com", "drive/v3/files", "comments", 1, false),
            RepliesGet => ("www.googleapis.com", "drive/v3/files", "comments", 3, false),
            RepliesList => ("www.googleapis.com", "drive/v3/files", "comments", 2, false),
        };
        if ids.len() != count
            || ids.iter().enumerate().any(|(index, id)| {
                id.is_empty()
                    || *id == "."
                    || *id == ".."
                    || (!(self == ValuesGet && index == 1)
                        && !id
                            .bytes()
                            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-')))
            })
            || post != body.is_some()
        {
            return Err(ReadError::InvalidRequest);
        }
        let mut url = Url::parse(&format!("https://{host}/{prefix}"))
            .map_err(|_| ReadError::InvalidRequest)?;
        {
            let mut path = url
                .path_segments_mut()
                .map_err(|_| ReadError::InvalidRequest)?;
            if let Some(first) = ids.first() {
                if suffix.starts_with(':') {
                    path.push(&format!("{first}{suffix}"));
                } else {
                    path.push(first);
                }
            }
            if !suffix.is_empty() && !suffix.starts_with(':') {
                path.push(suffix);
            }
            if let Some(second) = ids.get(1) {
                path.push(second);
            }
            if matches!(self, RepliesGet | RepliesList) {
                path.push("replies");
            }
            if let Some(third) = ids.get(2) {
                path.push(third);
            }
        }
        if !query.is_empty() || matches!(self, FilesDownload | RevisionsDownload) {
            let mut pairs = url.query_pairs_mut();
            for (key, value) in query {
                pairs.append_pair(key, value);
            }
            if matches!(self, FilesDownload | RevisionsDownload) {
                pairs.append_pair("alt", "media");
            }
        }
        if let Some(value) = body {
            noko_plugin_gdocs_core::validate_json(value).map_err(|_| ReadError::InvalidRequest)?;
        }
        let bytes = match body {
            Some(value) => {
                let mut value = value.clone();
                value.sort_all_objects();
                Bytes::from(serde_json::to_vec(&value).map_err(|_| ReadError::InvalidRequest)?)
            }
            None => Bytes::new(),
        };
        Ok((if post { Method::POST } else { Method::GET }, url, bytes))
    }
}

/// A bounded page sequence. A remaining cursor signals that the limit was reached.
#[derive(Debug)]
pub struct Pages {
    pub values: Vec<Value>,
    pub next_page_token: Option<String>,
}

/// Collect Drive list pages, retaining the continuation token when the limit is reached.
pub async fn execute_pages(
    operation: ReadOperation,
    ids: &[&str],
    query: &[(&str, &str)],
    bearer: &str,
    limit: PageLimit,
    max_page_bytes: u64,
    cancel: &CancellationToken,
) -> Result<Pages, ReadError> {
    execute_pages_with(
        operation,
        ids,
        query,
        bearer,
        limit,
        max_page_bytes,
        cancel,
        |request| request,
    )
    .await
}

/// Collect pages with a caller-supplied request transformation, for transport testing.
#[allow(clippy::too_many_arguments)]
pub async fn execute_pages_with<F>(
    operation: ReadOperation,
    ids: &[&str],
    query: &[(&str, &str)],
    bearer: &str,
    limit: PageLimit,
    max_page_bytes: u64,
    cancel: &CancellationToken,
    transform: F,
) -> Result<Pages, ReadError>
where
    F: Fn(Request<Bytes>) -> Request<Bytes>,
{
    if max_page_bytes == 0 {
        return Err(ReadError::InvalidRequest);
    }
    if !matches!(
        operation,
        ReadOperation::FilesList
            | ReadOperation::ChangesList
            | ReadOperation::DrivesList
            | ReadOperation::PermissionsList
            | ReadOperation::RevisionsList
            | ReadOperation::CommentsList
            | ReadOperation::RepliesList
    ) {
        return Err(ReadError::InvalidRequest);
    }
    let mut initial_tokens = query.iter().filter(|(key, _)| *key == "pageToken");
    let initial = initial_tokens.next().map(|(_, token)| *token);
    if initial_tokens.next().is_some() || initial == Some("") {
        return Err(ReadError::InvalidRequest);
    }
    let base_query: Vec<_> = query
        .iter()
        .copied()
        .filter(|(key, _)| *key != "pageToken")
        .collect();
    let mut values = Vec::new();
    let mut cursor = initial.map(str::to_owned);
    for _ in 0..limit.get() {
        let mut page_query = base_query.clone();
        if let Some(token) = &cursor {
            page_query.push(("pageToken", token));
        }
        let request = authenticated_request(operation, ids, &page_query, None, bearer)?;
        let bytes = execute_request(transform(request), max_page_bytes, cancel).await?;
        let value: Value = serde_json::from_slice(&bytes).map_err(|_| ReadError::ResponseBody)?;
        cursor = match value.get("nextPageToken") {
            None | Some(Value::Null) => None,
            Some(Value::String(token)) if !token.is_empty() => Some(token.clone()),
            _ => return Err(ReadError::ResponseBody),
        };
        values.push(value);
        if cursor.is_none() {
            break;
        }
    }
    Ok(Pages {
        values,
        next_page_token: cursor,
    })
}

/// Execute one bounded read. Redirects are refused and credentials never enter the URL.
pub async fn execute_read(
    operation: ReadOperation,
    ids: &[&str],
    query: &[(&str, &str)],
    body: Option<&Value>,
    bearer: &str,
    max_bytes: u64,
    cancel: &CancellationToken,
) -> Result<Vec<u8>, ReadError> {
    if max_bytes == 0 {
        return Err(ReadError::InvalidRequest);
    }
    let request = authenticated_request(operation, ids, query, body, bearer)?;
    execute_request(request, max_bytes, cancel).await
}

/// Build an authenticated request for an injected transport.
pub fn authenticated_request(
    operation: ReadOperation,
    ids: &[&str],
    query: &[(&str, &str)],
    body: Option<&Value>,
    bearer: &str,
) -> Result<Request<Bytes>, ReadError> {
    let (method, url, body) = operation.request(ids, query, body)?;
    let bearer = Zeroizing::new(format!("Bearer {bearer}"));
    let mut authorization =
        header::HeaderValue::from_str(&bearer).map_err(|_| ReadError::InvalidRequest)?;
    authorization.set_sensitive(true);
    Request::builder()
        .method(method)
        .uri(url.as_str())
        .header(header::AUTHORIZATION, authorization)
        .header(header::CONTENT_TYPE, "application/json")
        .body(body)
        .map_err(|_| ReadError::InvalidRequest)
}

async fn execute_request(
    request: Request<Bytes>,
    max_bytes: u64,
    cancel: &CancellationToken,
) -> Result<Vec<u8>, ReadError> {
    let client = noko_plugin_gdocs_core::transport(Default::default());
    execute_request_with(&client, request, max_bytes, cancel).await
}

/// Execute a prepared read with a caller-supplied transport.
pub async fn execute_request_with(
    client: &dyn HttpDoer,
    request: Request<Bytes>,
    max_bytes: u64,
    cancel: &CancellationToken,
) -> Result<Vec<u8>, ReadError> {
    if max_bytes == 0 {
        return Err(ReadError::InvalidRequest);
    }
    let response = client
        .execute(request, cancel)
        .await
        .map_err(|_| ReadError::Transport)?;
    if !response.status().is_success() {
        return Err(ReadError::Provider(response.status()));
    }
    read_body(response, max_bytes)
        .await
        .map_err(|_| ReadError::ResponseBody)
}

#[cfg(test)]
mod transport_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn page_limit_is_bounded_and_defaults_to_ten() {
        assert_eq!(PageLimit::default().get(), 10);
        assert!(PageLimit::new(0).is_err());
        assert_eq!(PageLimit::new(100).map(PageLimit::get).ok(), Some(100));
        assert!(PageLimit::new(101).is_err());
    }
    #[test]
    fn read_post_and_paths_are_bounded_to_fixed_hosts() {
        let result = ReadOperation::SpreadsheetGetByDataFilter.request(
            &["x_y"],
            &[],
            Some(&json!({"dataFilters":[]})),
        );
        let Ok((method, url, _)) = result else {
            panic!("valid request rejected")
        };
        assert_eq!(method, Method::POST);
        assert_eq!(
            url.as_str(),
            "https://sheets.googleapis.com/v4/spreadsheets/x_y:getByDataFilter"
        );
        assert!(ReadOperation::FilesGet.request(&[".."], &[], None).is_err());
        assert!(
            ReadOperation::FilesGet
                .request(&["x/y"], &[], None)
                .is_err()
        );
        assert!(
            ReadOperation::FilesGet
                .request(&["x"], &[], Some(&json!({})))
                .is_err()
        );
    }
    #[test]
    fn nested_drive_resources_and_media_are_correct() {
        let result = ReadOperation::RepliesGet.request(&["file", "comment", "reply"], &[], None);
        let Ok((_, url, _)) = result else {
            panic!("valid request rejected")
        };
        assert_eq!(
            url.path(),
            "/drive/v3/files/file/comments/comment/replies/reply"
        );
        let result = ReadOperation::FilesDownload.request(&["file"], &[], None);
        assert!(result.is_ok_and(|(_, url, _)| url.query() == Some("alt=media")));
    }
}

#[cfg(test)]
mod json_order_tests {
    use super::*;
    #[test]
    fn read_request_sorts_nested_wire_bytes() {
        let body = serde_json::json!({"z":[{"z":1,"a":2}],"a":3});
        let (_, _, bytes) = ReadOperation::SpreadsheetGetByDataFilter
            .request(&["sheet"], &[], Some(&body))
            .unwrap();
        assert_eq!(bytes.as_ref(), br#"{"a":3,"z":[{"a":2,"z":1}]}"#);
    }
}
