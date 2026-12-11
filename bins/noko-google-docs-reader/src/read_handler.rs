use std::{collections::BTreeMap, future::Future, pin::Pin};

use noko_plugin_gdocs_cli::{CommandHandler, serde_json};
use noko_plugin_gdocs_read::{
    PageLimit, ReadError, ReadOperation, authenticated_request, execute_pages_with,
    execute_request_with,
};
use noko_tool_kit::EnvMap;
use tokio_util::sync::CancellationToken;

pub struct Reader;

type Flags = BTreeMap<String, Option<String>>;

#[cfg(test)]
#[path = "reader_wire_tests.rs"]
mod reader_wire_tests;

impl CommandHandler for Reader {
    fn validate(&self, command: &str, flags: &Flags) -> Result<(), String> {
        let body = if matches!(
            command,
            "spreadsheet get-by-data-filter"
                | "values batch-get-by-data-filter"
                | "developer-metadata search"
        ) {
            Some(input_body(flags)?)
        } else {
            None
        };
        let planned = plan(command, flags, body)?;
        planned
            .operation
            .request(&planned.ids, &planned.query, planned.body.as_ref())
            .map_err(read_error)?;
        Ok(())
    }
    fn handle<'a>(
        &'a self,
        command: &'a str,
        flags: &'a Flags,
        credential: &'a str,
        env: &'a EnvMap,
    ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>> {
        Box::pin(async move { dispatch(command, flags, credential, env).await })
    }
}

fn value<'a>(flags: &'a Flags, name: &str) -> Option<&'a str> {
    flags.get(name).and_then(Option::as_deref)
}

fn required<'a>(flags: &'a Flags, name: &str) -> Result<&'a str, String> {
    value(flags, name)
        .filter(|v| !v.is_empty())
        .ok_or_else(|| "INVALID_ARGUMENT".to_owned())
}

fn operation_for(command: &str) -> Result<(ReadOperation, &'static [&'static str]), String> {
    use ReadOperation::*;
    Ok(match command {
        "document get" => (DocumentGet, &["document-id"]),
        "spreadsheet get" => (SpreadsheetGet, &["spreadsheet-id"]),
        "spreadsheet get-by-data-filter" => (SpreadsheetGetByDataFilter, &["spreadsheet-id"]),
        "values get" => (ValuesGet, &["spreadsheet-id", "range"]),
        "values batch-get" => (ValuesBatchGet, &["spreadsheet-id"]),
        "values batch-get-by-data-filter" => (ValuesBatchGetByDataFilter, &["spreadsheet-id"]),
        "developer-metadata get" => (DeveloperMetadataGet, &["spreadsheet-id", "metadata-id"]),
        "developer-metadata search" => (DeveloperMetadataSearch, &["spreadsheet-id"]),
        "about get" => (AboutGet, &[]),
        "changes start-token" => (ChangesGetStartPageToken, &[]),
        "changes list" => (ChangesList, &[]),
        "shared-drives list" => (DrivesList, &[]),
        "shared-drives get" => (DrivesGet, &["drive-id"]),
        "files list" => (FilesList, &[]),
        "files get" => (FilesGet, &["file-id"]),
        "files download" => (FilesDownload, &["file-id"]),
        "files export" => (FilesExport, &["file-id"]),
        "permissions list" => (PermissionsList, &["file-id"]),
        "permissions get" => (PermissionsGet, &["file-id", "permission-id"]),
        "comments list" => (CommentsList, &["file-id"]),
        "comments get" => (CommentsGet, &["file-id", "comment-id"]),
        "replies list" => (RepliesList, &["file-id", "comment-id"]),
        "replies get" => (RepliesGet, &["file-id", "comment-id", "reply-id"]),
        "revisions list" => (RevisionsList, &["file-id"]),
        "revisions get" => (RevisionsGet, &["file-id", "revision-id"]),
        "revisions download" => (RevisionsDownload, &["file-id", "revision-id"]),
        _ => return Err("FORBIDDEN_COMMAND".to_owned()),
    })
}

fn max_bytes(flags: &Flags) -> Result<u64, String> {
    const MIB: u64 = 1024 * 1024;
    value(flags, "max-bytes")
        .map_or(Ok(8 * MIB), |s| {
            s.parse::<u64>().map_err(|_| "INVALID_ARGUMENT".to_owned())
        })
        .and_then(|v| {
            if v == 0 {
                Err("INVALID_ARGUMENT".to_owned())
            } else {
                Ok(v.min(64 * MIB))
            }
        })
}

fn read_error(error: ReadError) -> String {
    let code = match error {
        ReadError::InvalidRequest | ReadError::InvalidPageLimit => "INVALID_ARGUMENT",
        ReadError::Transport => "TRANSPORT_FAILURE",
        ReadError::ResponseBody => "PROVIDER_RESPONSE_INVALID",
        ReadError::Provider(status) => match status.as_u16() {
            401 => "AUTH_REQUIRED",
            403 => "SCOPE_MISMATCH",
            429 => "RATE_LIMITED",
            409 | 412 => "STALE_REMOTE_STATE",
            _ => "PROVIDER_ERROR",
        },
    };
    code.to_owned()
}

struct ReadPlan<'a> {
    operation: ReadOperation,
    ids: Vec<&'a str>,
    query: Vec<(&'static str, &'a str)>,
    body: Option<serde_json::Value>,
    max_bytes: u64,
    page_limit: Option<PageLimit>,
}

fn plan<'a>(
    command: &str,
    flags: &'a Flags,
    body: Option<serde_json::Value>,
) -> Result<ReadPlan<'a>, String> {
    use ReadOperation::*;
    let (operation, id_names) = operation_for(command)?;
    let ids: Vec<&str> = id_names
        .iter()
        .map(|name| required(flags, name))
        .collect::<Result<_, _>>()?;
    let mut query = Vec::new();
    for (flag, param) in [
        ("drive-id", "driveId"),
        ("page-size", "pageSize"),
        ("page-token", "pageToken"),
        ("query", "q"),
        ("mime-type", "mimeType"),
        ("include-tabs-content", "includeTabsContent"),
        ("suggestions-view-mode", "suggestionsViewMode"),
    ] {
        if let Some(v) = value(flags, flag)
            && !(flag == "drive-id" && command == "shared-drives get")
        {
            query.push((param, v));
        }
    }
    if command == "values batch-get" {
        query.push(("ranges", required(flags, "range")?));
    }
    if command == "files export" {
        required(flags, "mime-type")?;
    }
    if command == "changes list" {
        required(flags, "page-token")?;
    }
    let needs_body = matches!(
        operation,
        SpreadsheetGetByDataFilter | ValuesBatchGetByDataFilter | DeveloperMetadataSearch
    );
    if needs_body != body.is_some() {
        return Err("INVALID_ARGUMENT".to_owned());
    }
    let max_bytes = max_bytes(flags)?;
    let page_limit = if flags.contains_key("page-all") {
        Some(
            value(flags, "max-pages").map_or(Ok(PageLimit::default()), |s| {
                s.parse::<u8>()
                    .map_err(|_| "INVALID_ARGUMENT".to_owned())
                    .and_then(|v| PageLimit::new(v).map_err(|_| "INVALID_ARGUMENT".to_owned()))
            })?,
        )
    } else {
        None
    };
    Ok(ReadPlan {
        operation,
        ids,
        query,
        body,
        max_bytes,
        page_limit,
    })
}

async fn dispatch(
    command: &str,
    flags: &Flags,
    credential: &str,
    env: &EnvMap,
) -> Result<String, String> {
    #[cfg(feature = "loopback-test")]
    if let Some(origin) = env.get("NOKO_GDOCS_TEST_LOOPBACK") {
        if !noko_plugin_gdocs_cli::is_test_loopback(origin) {
            return Err("VALIDATION_ERROR: invalid Google Documents loopback URL".into());
        }
        return dispatch_with(command, flags, credential, |mut request| {
            let path = request.uri().path_and_query().map_or("/", |p| p.as_str());
            *request.uri_mut() = format!("{origin}{path}")
                .parse()
                .expect("validated loopback origin");
            request
        })
        .await;
    }
    let _ = env;
    dispatch_with(command, flags, credential, |request| request).await
}

async fn dispatch_with<F>(
    command: &str,
    flags: &Flags,
    credential: &str,
    transform: F,
) -> Result<String, String>
where
    F: Fn(
        noko_httpx::http::Request<noko_httpx::bytes::Bytes>,
    ) -> noko_httpx::http::Request<noko_httpx::bytes::Bytes>,
{
    let body = if matches!(
        command,
        "spreadsheet get-by-data-filter"
            | "values batch-get-by-data-filter"
            | "developer-metadata search"
    ) {
        Some(input_body(flags)?)
    } else {
        None
    };
    let ReadPlan {
        operation,
        ids,
        query,
        body,
        max_bytes,
        page_limit,
    } = plan(command, flags, body)?;
    let cancel = CancellationToken::new();
    if let Some(limit) = page_limit {
        let pages = execute_pages_with(
            operation, &ids, &query, credential, limit, max_bytes, &cancel, transform,
        )
        .await
        .map_err(read_error)?;
        let mut output =
            serde_json::json!({"pages": pages.values, "nextPageToken": pages.next_page_token});
        output.sort_all_objects();
        let output = output.to_string();
        return scrub_provider_output(&output, credential).map_err(|_| "REDACTION_FAILURE".into());
    }
    let request = authenticated_request(operation, &ids, &query, body.as_ref(), credential)
        .map_err(read_error)?;
    let client = noko_plugin_gdocs_core::transport(Default::default());
    let bytes = execute_request_with(&client, transform(request), max_bytes, &cancel)
        .await
        .map_err(read_error)?;
    let text = String::from_utf8(bytes).map_err(|_| "PROVIDER_RESPONSE_INVALID".to_owned())?;
    let output =
        scrub_provider_output(&text, credential).map_err(|_| "REDACTION_FAILURE".to_owned())?;
    if let Some(path) = value(flags, "output") {
        let (root, leaf) = pinned_parent(path)?;
        if flags.contains_key("overwrite") {
            root.write_atomic(&leaf, output.as_bytes(), 0o600)
        } else {
            root.publish_seed(&leaf, output.as_bytes())
        }
        .map_err(|_| "INVALID_ARGUMENT".to_owned())?;
        return Ok("{}".to_owned());
    }
    Ok(output)
}

fn scrub_provider_output(
    output: &str,
    credential: &str,
) -> Result<String, noko_redact::RedactionFailure> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    redactor.register_exact_secret(credential);
    if serde_json::from_str::<serde_json::Value>(output).is_ok() {
        redactor.scrub_json_response(output)
    } else {
        redactor.scrub_response(output)
    }
}

fn input_body(flags: &Flags) -> Result<serde_json::Value, String> {
    let (root, leaf) = pinned_parent(required(flags, "input-file")?)?;
    let input = root
        .read_file(&leaf, 8 * 1024 * 1024)
        .map_err(|_| "INVALID_ARGUMENT".to_owned())?;
    serde_json::from_slice(&input).map_err(|_| "INVALID_ARGUMENT".to_owned())
}

fn pinned_parent(path: &str) -> Result<(noko_fsafe::Root, String), String> {
    let path = std::path::Path::new(path);
    let leaf = path
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "INVALID_ARGUMENT".to_owned())?;
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| std::path::Path::new("."));
    let root =
        noko_fsafe::Root::open(parent, true, None).map_err(|_| "INVALID_ARGUMENT".to_owned())?;
    Ok((root, leaf.to_owned()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_plugin_gdocs_core::{DocProduct, DocRole, catalog};

    #[test]
    fn every_reader_command_constructs_its_provider_request() {
        let cases = [
            ("document get", "/v1/documents/doc", false),
            ("spreadsheet get", "/v4/spreadsheets/sheet", false),
            (
                "spreadsheet get-by-data-filter",
                "/v4/spreadsheets/sheet:getByDataFilter",
                true,
            ),
            ("values get", "/v4/spreadsheets/sheet/values/A1", false),
            (
                "values batch-get",
                "/v4/spreadsheets/sheet/values:batchGet",
                false,
            ),
            (
                "values batch-get-by-data-filter",
                "/v4/spreadsheets/sheet/values:batchGetByDataFilter",
                true,
            ),
            (
                "developer-metadata get",
                "/v4/spreadsheets/sheet/developerMetadata/meta",
                false,
            ),
            (
                "developer-metadata search",
                "/v4/spreadsheets/sheet/developerMetadata:search",
                true,
            ),
            ("about get", "/drive/v3/about", false),
            (
                "changes start-token",
                "/drive/v3/changes/startPageToken",
                false,
            ),
            ("changes list", "/drive/v3/changes", false),
            ("shared-drives list", "/drive/v3/drives", false),
            ("shared-drives get", "/drive/v3/drives/drive", false),
            ("files list", "/drive/v3/files", false),
            ("files get", "/drive/v3/files/file", false),
            ("files download", "/drive/v3/files/file", false),
            ("files export", "/drive/v3/files/file/export", false),
            (
                "permissions list",
                "/drive/v3/files/file/permissions",
                false,
            ),
            (
                "permissions get",
                "/drive/v3/files/file/permissions/permission",
                false,
            ),
            ("comments list", "/drive/v3/files/file/comments", false),
            (
                "comments get",
                "/drive/v3/files/file/comments/comment",
                false,
            ),
            (
                "replies list",
                "/drive/v3/files/file/comments/comment/replies",
                false,
            ),
            (
                "replies get",
                "/drive/v3/files/file/comments/comment/replies/reply",
                false,
            ),
            ("revisions list", "/drive/v3/files/file/revisions", false),
            (
                "revisions get",
                "/drive/v3/files/file/revisions/revision",
                false,
            ),
            (
                "revisions download",
                "/drive/v3/files/file/revisions/revision",
                false,
            ),
        ];
        let flags: Flags = [
            ("document-id", "doc"),
            ("spreadsheet-id", "sheet"),
            ("range", "A1"),
            ("metadata-id", "meta"),
            ("drive-id", "drive"),
            ("file-id", "file"),
            ("permission-id", "permission"),
            ("comment-id", "comment"),
            ("reply-id", "reply"),
            ("revision-id", "revision"),
            ("page-size", "12"),
            ("page-token", "cursor"),
            ("query", "name = 'test'"),
            ("mime-type", "text/plain"),
            ("include-tabs-content", "true"),
            ("suggestions-view-mode", "PREVIEW_WITHOUT_SUGGESTIONS"),
        ]
        .into_iter()
        .map(|(k, v)| (k.into(), Some(v.into())))
        .collect();
        let body = serde_json::json!({"dataFilters": [{"a1Range": "A1"}]});
        for (command, path, post) in cases {
            let supported: Flags = flags
                .iter()
                .filter(|(key, _)| catalog::flags(command).contains(&key.as_str()))
                .map(|(key, value)| (key.clone(), value.clone()))
                .collect();
            let plan = plan(command, &supported, post.then(|| body.clone())).expect(command);
            let (method, url, bytes) = plan
                .operation
                .request(&plan.ids, &plan.query, plan.body.as_ref())
                .expect(command);
            assert_eq!(
                method.as_str(),
                if post { "POST" } else { "GET" },
                "{command}"
            );
            assert_eq!(url.path(), path, "{command}");
            let query: BTreeMap<_, _> = url.query_pairs().into_owned().collect();
            for (key, expected) in [
                ("pageSize", "12"),
                ("pageToken", "cursor"),
                ("q", "name = 'test'"),
                ("mimeType", "text/plain"),
                ("includeTabsContent", "true"),
                ("suggestionsViewMode", "PREVIEW_WITHOUT_SUGGESTIONS"),
            ] {
                let flag = match key {
                    "pageSize" => "page-size",
                    "pageToken" => "page-token",
                    "q" => "query",
                    "mimeType" => "mime-type",
                    "includeTabsContent" => "include-tabs-content",
                    _ => "suggestions-view-mode",
                };
                assert_eq!(
                    query.get(key).map(String::as_str),
                    catalog::flags(command).contains(&flag).then_some(expected),
                    "{command}: {key}"
                );
            }
            assert_eq!(
                query.get("driveId").map(String::as_str),
                (command != "shared-drives get" && catalog::flags(command).contains(&"drive-id"))
                    .then_some("drive"),
                "{command}"
            );
            assert_eq!(
                query.get("ranges").map(String::as_str),
                (command == "values batch-get").then_some("A1"),
                "{command}"
            );
            assert_eq!(
                query.get("alt").map(String::as_str),
                matches!(command, "files download" | "revisions download").then_some("media"),
                "{command}"
            );
            if post {
                assert_eq!(
                    serde_json::from_slice::<serde_json::Value>(&bytes).expect("body"),
                    body,
                    "{command}"
                );
            } else {
                assert!(bytes.is_empty(), "{command}");
            }
        }
        let count: usize = [DocProduct::Docs, DocProduct::Sheets, DocProduct::Drive]
            .into_iter()
            .map(|p| catalog::commands(p, DocRole::Reader).len())
            .sum();
        assert_eq!(count, cases.len());
        assert!(plan("files delete", &flags, None).is_err());
    }

    #[test]
    fn data_filter_input_file_populates_plan_body() {
        let dir = tempfile::tempdir().expect("temporary directory");
        let path = dir
            .path()
            .canonicalize()
            .expect("canonical directory")
            .join("filter.json");
        std::fs::write(&path, br#"{"dataFilters":[{"a1Range":"A1"}]}"#).expect("fixture");
        let flags: Flags = [
            ("spreadsheet-id".into(), Some("sheet".into())),
            (
                "input-file".into(),
                Some(path.to_string_lossy().into_owned()),
            ),
        ]
        .into_iter()
        .collect();
        let planned = plan(
            "spreadsheet get-by-data-filter",
            &flags,
            Some(input_body(&flags).expect("input")),
        )
        .expect("plan");
        let (_, _, bytes) = planned
            .operation
            .request(&planned.ids, &planned.query, planned.body.as_ref())
            .expect("request");
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&bytes).expect("body"),
            serde_json::json!({"dataFilters":[{"a1Range":"A1"}]})
        );
    }

    #[test]
    fn page_all_plan_preserves_initial_cursor_and_limit() {
        let flags: Flags = [
            ("page-all", None),
            ("max-pages", Some("3")),
            ("page-token", Some("cursor")),
        ]
        .into_iter()
        .map(|(k, v)| (k.into(), v.map(str::to_owned)))
        .collect();
        let planned = plan("changes list", &flags, None).expect("plan");
        assert_eq!(planned.page_limit.map(PageLimit::get), Some(3));
        assert!(planned.query.contains(&("pageToken", "cursor")));
        assert!(plan("changes list", &Flags::new(), None).is_err());
    }

    #[test]
    fn response_limit_is_clamped_and_invalid_values_are_rejected() {
        let mut flags = Flags::new();
        assert_eq!(max_bytes(&flags), Ok(8 * 1024 * 1024));
        flags.insert("max-bytes".into(), Some("0".into()));
        assert_eq!(max_bytes(&flags), Err("INVALID_ARGUMENT".into()));
        flags.insert("max-bytes".into(), Some(u64::MAX.to_string()));
        assert_eq!(max_bytes(&flags), Ok(64 * 1024 * 1024));
        flags.insert("max-bytes".into(), Some("invalid".into()));
        assert_eq!(max_bytes(&flags), Err("INVALID_ARGUMENT".into()));
    }

    #[test]
    fn provider_errors_keep_actionable_classification() {
        for (status, expected) in [
            (401, "AUTH_REQUIRED"),
            (403, "SCOPE_MISMATCH"),
            (409, "STALE_REMOTE_STATE"),
            (412, "STALE_REMOTE_STATE"),
            (429, "RATE_LIMITED"),
        ] {
            assert_eq!(
                read_error(ReadError::Provider(status.try_into().expect("HTTP status"))),
                expected
            );
        }
        assert_eq!(read_error(ReadError::Transport), "TRANSPORT_FAILURE");
        assert_eq!(read_error(ReadError::InvalidRequest), "INVALID_ARGUMENT");
    }

    #[tokio::test]
    async fn missing_resource_identifier_is_rejected_before_transport() {
        let result = dispatch("document get", &Flags::new(), "synthetic", &EnvMap::new()).await;
        assert_eq!(result, Err("INVALID_ARGUMENT".to_owned()));
    }
}
