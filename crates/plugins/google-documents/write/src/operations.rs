use crate::{MAX_REQUEST_BYTES, WriteError};
use bytes::Bytes;
use http::Method;
use noko_plugin_gdocs_core::{DocProduct, DocRole, scope, validate_json};
use serde_json::{Value, json};
use url::Url;

/// Catalogued mutations; upload variants require the separate resumable upload flow.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum WriteOperation {
    DocumentCreate,
    DocumentBatchUpdate,
    SpreadsheetCreate,
    SpreadsheetBatchUpdate,
    SheetCopyTo,
    ValuesAppend,
    ValuesUpdate,
    ValuesClear,
    ValuesBatchUpdate,
    ValuesBatchClear,
    ValuesBatchClearByDataFilter,
    ValuesBatchUpdateByDataFilter,
    FoldersCreate,
    FilesUpload,
    FilesCopy,
    FilesReplaceContent,
    FilesRename,
    FilesMove,
    FilesTrash,
    FilesUntrash,
    FilesDelete,
    PermissionsCreate,
    PermissionsUpdate,
    PermissionsDelete,
    CommentsCreate,
    CommentsUpdate,
    CommentsDelete,
    RepliesCreate,
    RepliesUpdate,
    RepliesDelete,
    RevisionsUpdate,
}

impl WriteOperation {
    /// The single OAuth scope required to obtain a token for this operation.
    #[must_use]
    pub const fn scope(self) -> &'static str {
        use WriteOperation::*;
        let product = match self {
            DocumentCreate | DocumentBatchUpdate => DocProduct::Docs,
            SpreadsheetCreate
            | SpreadsheetBatchUpdate
            | SheetCopyTo
            | ValuesAppend
            | ValuesUpdate
            | ValuesClear
            | ValuesBatchUpdate
            | ValuesBatchClear
            | ValuesBatchClearByDataFilter
            | ValuesBatchUpdateByDataFilter => DocProduct::Sheets,
            _ => DocProduct::Drive,
        };
        scope(product, DocRole::Writer)
    }

    /// Build a fixed-host REST request, encoding identifiers as individual path segments.
    pub fn request(
        self,
        ids: &[&str],
        query: &[(&str, &str)],
        body: Option<&Value>,
    ) -> Result<(Method, Url, Bytes), WriteError> {
        use WriteOperation::*;
        let (host, prefix, method, count, kind) = match self {
            DocumentCreate => ("docs.googleapis.com", "v1/documents", Method::POST, 0, 0),
            DocumentBatchUpdate => ("docs.googleapis.com", "v1/documents", Method::POST, 1, 1),
            SpreadsheetCreate => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                Method::POST,
                0,
                0,
            ),
            SpreadsheetBatchUpdate => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                Method::POST,
                1,
                1,
            ),
            SheetCopyTo => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                Method::POST,
                2,
                2,
            ),
            ValuesAppend => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                Method::POST,
                2,
                3,
            ),
            ValuesUpdate => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                Method::PUT,
                2,
                4,
            ),
            ValuesClear => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                Method::POST,
                2,
                5,
            ),
            ValuesBatchUpdate => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                Method::POST,
                1,
                6,
            ),
            ValuesBatchClear => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                Method::POST,
                1,
                7,
            ),
            ValuesBatchClearByDataFilter => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                Method::POST,
                1,
                8,
            ),
            ValuesBatchUpdateByDataFilter => (
                "sheets.googleapis.com",
                "v4/spreadsheets",
                Method::POST,
                1,
                9,
            ),
            FoldersCreate => ("www.googleapis.com", "drive/v3/files", Method::POST, 0, 0),
            FilesUpload => (
                "www.googleapis.com",
                "upload/drive/v3/files",
                Method::POST,
                0,
                0,
            ),
            FilesReplaceContent => (
                "www.googleapis.com",
                "upload/drive/v3/files",
                Method::PATCH,
                1,
                0,
            ),
            FilesCopy => ("www.googleapis.com", "drive/v3/files", Method::POST, 1, 10),
            FilesRename | FilesMove | FilesTrash | FilesUntrash => {
                ("www.googleapis.com", "drive/v3/files", Method::PATCH, 1, 0)
            }
            FilesDelete => ("www.googleapis.com", "drive/v3/files", Method::DELETE, 1, 0),
            PermissionsCreate => ("www.googleapis.com", "drive/v3/files", Method::POST, 1, 11),
            PermissionsUpdate => ("www.googleapis.com", "drive/v3/files", Method::PATCH, 2, 11),
            PermissionsDelete => (
                "www.googleapis.com",
                "drive/v3/files",
                Method::DELETE,
                2,
                11,
            ),
            CommentsCreate => ("www.googleapis.com", "drive/v3/files", Method::POST, 1, 12),
            CommentsUpdate => ("www.googleapis.com", "drive/v3/files", Method::PATCH, 2, 12),
            CommentsDelete => (
                "www.googleapis.com",
                "drive/v3/files",
                Method::DELETE,
                2,
                12,
            ),
            RepliesCreate => ("www.googleapis.com", "drive/v3/files", Method::POST, 2, 13),
            RepliesUpdate => ("www.googleapis.com", "drive/v3/files", Method::PATCH, 3, 13),
            RepliesDelete => (
                "www.googleapis.com",
                "drive/v3/files",
                Method::DELETE,
                3,
                13,
            ),
            RevisionsUpdate => ("www.googleapis.com", "drive/v3/files", Method::PATCH, 2, 14),
        };
        if ids.len() != count
            || ids.iter().enumerate().any(|(index, s)| {
                s.is_empty()
                    || *s == "."
                    || *s == ".."
                    || s.len() > 4096
                    || s.chars().any(char::is_control)
                    || (!(index == 1 && matches!(self, ValuesAppend | ValuesUpdate | ValuesClear))
                        && !s
                            .bytes()
                            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-')))
            })
            || query.len() > 100
            || query.iter().any(|(k, v)| {
                k.is_empty()
                    || k.len() > 4096
                    || v.len() > 8192
                    || k.chars().any(char::is_control)
                    || v.chars().any(char::is_control)
            })
        {
            return Err(WriteError::InvalidRequest);
        }
        let generated = match self {
            FilesTrash if body.is_none() => Some(json!({"trashed": true})),
            FilesUntrash if body.is_none() => Some(json!({"trashed": false})),
            FoldersCreate => {
                let mut object = body
                    .and_then(Value::as_object)
                    .cloned()
                    .ok_or(WriteError::InvalidRequest)?;
                if object
                    .get("mimeType")
                    .is_some_and(|v| v != "application/vnd.google-apps.folder")
                {
                    return Err(WriteError::InvalidRequest);
                }
                object.insert(
                    "mimeType".to_owned(),
                    json!("application/vnd.google-apps.folder"),
                );
                Some(Value::Object(object))
            }
            _ => None,
        };
        if matches!(self, FilesTrash | FilesUntrash) && body.is_some() {
            return Err(WriteError::InvalidRequest);
        }
        let selected = generated.as_ref().or(body);
        if matches!(self, DocumentBatchUpdate | SpreadsheetBatchUpdate) {
            let allowed = if self == DocumentBatchUpdate {
                noko_plugin_gdocs_core::catalog::DOCS_BATCH_REQUESTS
            } else {
                noko_plugin_gdocs_core::catalog::SHEETS_BATCH_REQUESTS
            };
            let requests = body
                .and_then(|v| v.get("requests"))
                .and_then(Value::as_array)
                .ok_or(WriteError::InvalidRequest)?;
            if requests.iter().any(|request| {
                request.as_object().is_none_or(|object| {
                    object.len() != 1 || !object.keys().all(|key| allowed.contains(&key.as_str()))
                })
            }) {
                return Err(WriteError::InvalidRequest);
            }
        }
        if self == FilesRename
            && (!body.and_then(Value::as_object).is_some_and(|object| {
                object.len() == 1
                    && object
                        .get("name")
                        .and_then(Value::as_str)
                        .is_some_and(|s| !s.is_empty())
            }) || query
                .iter()
                .any(|(key, _)| matches!(*key, "addParents" | "removeParents")))
        {
            return Err(WriteError::InvalidRequest);
        }
        if self == FilesMove
            && (!body
                .and_then(Value::as_object)
                .is_some_and(|object| object.is_empty())
                || !query.iter().any(|(key, value)| {
                    matches!(*key, "addParents" | "removeParents") && !value.is_empty()
                }))
        {
            return Err(WriteError::InvalidRequest);
        }
        if (method == Method::DELETE) == selected.is_some() {
            return Err(WriteError::InvalidRequest);
        }
        let bytes = if let Some(value) = selected {
            validate_json(value).map_err(|_| WriteError::InvalidRequest)?;
            let mut value = value.clone();
            value.sort_all_objects();
            let bytes = serde_json::to_vec(&value).map_err(|_| WriteError::InvalidRequest)?;
            if bytes.len() > MAX_REQUEST_BYTES {
                return Err(WriteError::InputTooLarge);
            }
            Bytes::from(bytes)
        } else {
            Bytes::new()
        };
        let mut url = Url::parse(&format!("https://{host}/{prefix}"))
            .map_err(|_| WriteError::InvalidRequest)?;
        {
            let mut path = url
                .path_segments_mut()
                .map_err(|_| WriteError::InvalidRequest)?;
            if let Some(first) = ids.first() {
                if kind == 1 {
                    path.push(&format!("{first}:batchUpdate"));
                } else {
                    path.push(first);
                }
            }
            match kind {
                2 => {
                    path.push("sheets");
                    path.push(&format!("{}:copyTo", ids[1]));
                }
                3..=5 => {
                    path.push("values");
                    let suffix = match kind {
                        3 => ":append",
                        5 => ":clear",
                        _ => "",
                    };
                    path.push(&format!("{}{suffix}", ids[1]));
                }
                6..=9 => {
                    path.push(match kind {
                        6 => "values:batchUpdate",
                        7 => "values:batchClear",
                        8 => "values:batchClearByDataFilter",
                        _ => "values:batchUpdateByDataFilter",
                    });
                }
                10 => {
                    path.push("copy");
                }
                11 | 12 | 14 => {
                    path.push(match kind {
                        11 => "permissions",
                        12 => "comments",
                        _ => "revisions",
                    });
                    if let Some(second) = ids.get(1) {
                        path.push(second);
                    }
                }
                13 => {
                    path.push("comments");
                    path.push(ids[1]);
                    path.push("replies");
                    if let Some(third) = ids.get(2) {
                        path.push(third);
                    }
                }
                _ => {}
            }
        }
        if matches!(self, FilesUpload | FilesReplaceContent)
            && query.iter().any(|(key, _)| *key == "uploadType")
        {
            return Err(WriteError::InvalidRequest);
        }
        if !query.is_empty() || matches!(self, FilesUpload | FilesReplaceContent) {
            let mut pairs = url.query_pairs_mut();
            for (k, v) in query {
                pairs.append_pair(k, v);
            }
            if matches!(self, FilesUpload | FilesReplaceContent) {
                pairs.append_pair("uploadType", "resumable");
            }
        }
        Ok((method, url, bytes))
    }
}

#[cfg(test)]
mod json_order_tests {
    use super::*;
    #[test]
    fn write_request_sorts_nested_wire_bytes() {
        let body = json!({"z":[{"z":1,"a":2}],"a":3});
        let (_, _, bytes) = WriteOperation::DocumentCreate
            .request(&[], &[], Some(&body))
            .unwrap();
        assert_eq!(bytes.as_ref(), br#"{"a":3,"z":[{"a":2,"z":1}]}"#);
    }
}
