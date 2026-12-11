use std::{collections::BTreeMap, future::Future, pin::Pin};

use noko_plugin_gdocs_cli::{
    CommandHandler,
    serde_json::{self, Value, json},
};
use noko_plugin_gdocs_write::{WriteError, WriteOperation, execute_upload, execute_write};
use noko_tool_kit::EnvMap;
use tokio_util::sync::CancellationToken;

type Flags = BTreeMap<String, Option<String>>;
pub struct Writer;

#[cfg(test)]
#[path = "writer_wire_tests.rs"]
mod writer_wire_tests;

impl CommandHandler for Writer {
    fn validate(&self, command: &str, flags: &Flags) -> Result<(), String> {
        match plan(command, flags)? {
            Plan::Write {
                operation,
                ids,
                query,
                body,
            } => {
                operation
                    .request(&ids, &query, body.as_ref())
                    .map_err(error)?;
            }
            Plan::Upload { .. } => {}
        }
        Ok(())
    }
    fn handle<'a>(
        &'a self,
        command: &'a str,
        flags: &'a Flags,
        credential: &'a str,
        _env: &'a EnvMap,
    ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>> {
        Box::pin(async move { dispatch(command, flags, credential).await })
    }
}

fn value<'a>(flags: &'a Flags, name: &str) -> Option<&'a str> {
    flags.get(name).and_then(Option::as_deref)
}
fn required<'a>(flags: &'a Flags, name: &str) -> Result<&'a str, String> {
    value(flags, name)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "INVALID_ARGUMENT".into())
}
fn input(flags: &Flags) -> Result<Value, String> {
    let names = [
        "json",
        "json-file",
        "input-file",
        "json-values",
        "text",
        "values",
    ];
    if names
        .iter()
        .filter(|name| value(flags, name).is_some())
        .count()
        != 1
    {
        return Err("INVALID_ARGUMENT".into());
    }
    if let Some(text) = value(flags, "text") {
        return Ok(
            json!({"requests": [{"insertText": {"text": text, "endOfSegmentLocation": {}}}]}),
        );
    }
    if let Some(values) = value(flags, "values") {
        let data: Value = serde_json::from_str(values).map_err(|_| "INVALID_ARGUMENT")?;
        if !data
            .as_array()
            .is_some_and(|rows| rows.iter().all(Value::is_array))
        {
            return Err("INVALID_ARGUMENT".into());
        }
        return Ok(data);
    }
    let bytes = if let Some(s) = value(flags, "json").or_else(|| value(flags, "json-values")) {
        s.as_bytes().to_vec()
    } else {
        let path = std::path::Path::new(
            value(flags, "json-file")
                .or_else(|| value(flags, "input-file"))
                .ok_or("INVALID_ARGUMENT")?,
        );
        let leaf = path
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or("INVALID_ARGUMENT")?;
        let parent = path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or_else(|| std::path::Path::new("."));
        let root = noko_fsafe::Root::open(parent, true, None).map_err(|_| "INVALID_ARGUMENT")?;
        root.read_file(leaf, 8 * 1024 * 1024)
            .map_err(|_| "INVALID_ARGUMENT")?
    };
    serde_json::from_slice(&bytes).map_err(|_| "INVALID_ARGUMENT".into())
}
fn confirm<'a>(flags: &'a Flags, id: &str, confirmation: &str) -> Result<&'a str, String> {
    let target = required(flags, id)?;
    if required(flags, confirmation)? != target {
        return Err("INVALID_ARGUMENT".into());
    }
    Ok(target)
}

fn upload_input(flags: &Flags) -> Result<Vec<u8>, String> {
    let max = value(flags, "max-bytes")
        .unwrap_or("8388608")
        .parse::<u64>()
        .map_err(|_| "INVALID_ARGUMENT")?;
    if max == 0 || max > noko_plugin_gdocs_write::upload::MAX_UPLOAD_SIZE as u64 {
        return Err("INVALID_ARGUMENT".into());
    }
    let path = std::path::Path::new(required(flags, "input")?);
    let leaf = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or("INVALID_ARGUMENT")?;
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| std::path::Path::new("."));
    let root = noko_fsafe::Root::open(parent, true, None).map_err(|_| "INVALID_ARGUMENT")?;
    root.read_file(leaf, max)
        .map_err(|_| "INVALID_ARGUMENT".into())
}

fn error(error: WriteError) -> String {
    match error {
        WriteError::InvalidRequest => "INVALID_ARGUMENT",
        WriteError::UnsupportedOperation => "COMMAND_UNAVAILABLE",
        WriteError::InputTooLarge => "INPUT_TOO_LARGE",
        WriteError::Transport => "TRANSPORT_FAILURE",
        WriteError::OutcomeUnknown | WriteError::ResponseBody => "OUTCOME_UNKNOWN",
        WriteError::Provider(status) => match status.as_u16() {
            401 => "AUTH_REQUIRED",
            403 => "SCOPE_MISMATCH",
            429 => "RATE_LIMITED",
            409 | 412 => "STALE_REMOTE_STATE",
            _ => "PROVIDER_ERROR",
        },
    }
    .into()
}
enum Plan<'a> {
    Write {
        operation: WriteOperation,
        ids: Vec<&'a str>,
        query: Vec<(&'a str, &'a str)>,
        body: Option<Value>,
    },
    Upload {
        body: Value,
        payload: Vec<u8>,
    },
}

fn plan<'a>(command: &str, flags: &'a Flags) -> Result<Plan<'a>, String> {
    use WriteOperation::*;
    if command == "files upload" {
        return Ok(Plan::Upload {
            body: json!({"name": required(flags, "name")?, "parents": [required(flags, "parent-id")?], "mimeType": required(flags, "mime-type")?}),
            payload: upload_input(flags)?,
        });
    }
    if command == "files replace-content" {
        // The current writer cannot look up modifiedTime before replacing content.
        return Err("COMMAND_UNAVAILABLE".into());
    }
    let mut query = Vec::new();
    let (operation, ids, body): (WriteOperation, Vec<&str>, Option<Value>) = match command {
        "document create" => (
            DocumentCreate,
            vec![],
            Some(
                if value(flags, "json").is_some() || value(flags, "json-file").is_some() {
                    input(flags)?
                } else {
                    json!({"title": required(flags, "title")?})
                },
            ),
        ),
        "document batch-update" => (
            DocumentBatchUpdate,
            vec![required(flags, "document-id")?],
            Some(input(flags)?),
        ),
        "spreadsheet create" => (
            SpreadsheetCreate,
            vec![],
            Some(json!({"properties": {"title": required(flags, "title")?}})),
        ),
        "spreadsheet batch-update" => {
            let id = required(flags, "spreadsheet-id")?;
            if required(flags, "confirm-spreadsheet-id")? != id {
                return Err("INVALID_ARGUMENT".into());
            }
            (SpreadsheetBatchUpdate, vec![id], Some(input(flags)?))
        }
        "sheet copy-to" => (
            SheetCopyTo,
            vec![
                required(flags, "spreadsheet-id")?,
                required(flags, "sheet-id")?,
            ],
            Some(
                json!({"destinationSpreadsheetId": required(flags, "destination-spreadsheet-id")?}),
            ),
        ),
        "values append" | "values update" => {
            let data = input(flags)?;
            let body = if data.is_array() {
                json!({"values": data, "majorDimension": value(flags, "major-dimension").unwrap_or("ROWS")})
            } else {
                data
            };
            (
                if command == "values append" {
                    ValuesAppend
                } else {
                    ValuesUpdate
                },
                vec![
                    required(flags, "spreadsheet-id")?,
                    required(flags, "range")?,
                ],
                Some(body),
            )
        }
        "values clear" => {
            let range = required(flags, "range")?;
            if required(flags, "confirm-range")? != range {
                return Err("INVALID_ARGUMENT".into());
            }
            (
                ValuesClear,
                vec![required(flags, "spreadsheet-id")?, range],
                Some(json!({})),
            )
        }
        "values batch-update"
        | "values batch-clear"
        | "values batch-clear-by-data-filter"
        | "values batch-update-by-data-filter" => {
            if command.contains("batch-clear") && !flags.contains_key("confirm-clear") {
                return Err("INVALID_ARGUMENT".into());
            }
            let op = match command {
                "values batch-update" => ValuesBatchUpdate,
                "values batch-clear" => ValuesBatchClear,
                "values batch-clear-by-data-filter" => ValuesBatchClearByDataFilter,
                _ => ValuesBatchUpdateByDataFilter,
            };
            (
                op,
                vec![required(flags, "spreadsheet-id")?],
                Some(input(flags)?),
            )
        }
        "folders create" => (
            FoldersCreate,
            vec![],
            Some(
                json!({"name": required(flags, "name")?, "parents": [required(flags, "parent-id")?]}),
            ),
        ),
        "comments create" => (
            CommentsCreate,
            vec![required(flags, "file-id")?],
            Some(json!({"content": required(flags, "content")?})),
        ),
        "replies create" => (
            RepliesCreate,
            vec![required(flags, "file-id")?, required(flags, "comment-id")?],
            Some(json!({"content": required(flags, "content")?})),
        ),
        "files copy" => {
            let id = confirm(flags, "file-id", "confirm-file-id")?;
            let mut body = serde_json::Map::new();
            if let Some(name) = value(flags, "name") {
                body.insert("name".into(), json!(name));
            }
            if let Some(parent) = value(flags, "parent-id") {
                body.insert("parents".into(), json!([parent]));
            }
            (FilesCopy, vec![id], Some(Value::Object(body)))
        }
        "files rename" | "files move" | "files trash" | "files untrash" | "files delete" => {
            let id = confirm(flags, "file-id", "confirm-file-id")?;
            if value(flags, "expected-modified-time").is_some() {
                return Err("COMMAND_UNAVAILABLE".into());
            }
            match command {
                "files rename" => (
                    FilesRename,
                    vec![id],
                    Some(json!({"name": required(flags, "name")?})),
                ),
                "files move" => {
                    if let Some(v) = value(flags, "add-parents") {
                        query.push(("addParents", v));
                    }
                    if let Some(v) = value(flags, "remove-parents") {
                        query.push(("removeParents", v));
                    }
                    if query.is_empty() {
                        return Err("INVALID_ARGUMENT".into());
                    }
                    (FilesMove, vec![id], Some(json!({})))
                }
                "files trash" => (FilesTrash, vec![id], None),
                "files untrash" => (FilesUntrash, vec![id], None),
                _ => {
                    if !flags.contains_key("acknowledge-permanent-delete") {
                        return Err("INVALID_ARGUMENT".into());
                    }
                    (FilesDelete, vec![id], None)
                }
            }
        }
        "permissions create" => {
            let kind = required(flags, "type")?;
            if matches!(kind, "domain" | "anyone")
                && !flags.contains_key("acknowledge-broad-access")
            {
                return Err("INVALID_ARGUMENT".into());
            }
            let mut body = serde_json::Map::new();
            body.insert("type".into(), json!(kind));
            body.insert("role".into(), json!(required(flags, "role")?));
            if let Some(email) = value(flags, "email") {
                body.insert("emailAddress".into(), json!(email));
            }
            if let Some(domain) = value(flags, "domain") {
                body.insert("domain".into(), json!(domain));
            }
            (
                PermissionsCreate,
                vec![required(flags, "file-id")?],
                Some(Value::Object(body)),
            )
        }
        "permissions update" | "permissions delete" => {
            let id = confirm(flags, "permission-id", "confirm-permission-id")?;
            if value(flags, "expected-role").is_some() {
                return Err("COMMAND_UNAVAILABLE".into());
            }
            let file = required(flags, "file-id")?;
            if command == "permissions update" {
                (
                    PermissionsUpdate,
                    vec![file, id],
                    Some(json!({"role": required(flags, "role")?})),
                )
            } else {
                (PermissionsDelete, vec![file, id], None)
            }
        }
        "comments update" | "comments delete" => {
            let id = confirm(flags, "comment-id", "confirm-comment-id")?;
            let file = required(flags, "file-id")?;
            if command == "comments update" {
                (
                    CommentsUpdate,
                    vec![file, id],
                    Some(json!({"content": required(flags, "content")?})),
                )
            } else {
                (CommentsDelete, vec![file, id], None)
            }
        }
        "replies update" | "replies delete" => {
            let id = confirm(flags, "reply-id", "confirm-reply-id")?;
            let ids = vec![
                required(flags, "file-id")?,
                required(flags, "comment-id")?,
                id,
            ];
            if command == "replies update" {
                (
                    RepliesUpdate,
                    ids,
                    Some(json!({"content": required(flags, "content")?})),
                )
            } else {
                (RepliesDelete, ids, None)
            }
        }
        "revisions update" => {
            let id = confirm(flags, "revision-id", "confirm-revision-id")?;
            let mut body = serde_json::Map::new();
            if flags.contains_key("keep-forever") {
                body.insert("keepForever".into(), json!(true));
            }
            if flags.contains_key("publish") {
                body.insert("published".into(), json!(true));
            }
            if body.is_empty() {
                return Err("INVALID_ARGUMENT".into());
            }
            (
                RevisionsUpdate,
                vec![required(flags, "file-id")?, id],
                Some(Value::Object(body)),
            )
        }
        _ => return Err("COMMAND_UNAVAILABLE".into()),
    };
    if let Some(option) = value(flags, "value-input-option") {
        query.push(("valueInputOption", option));
    }
    Ok(Plan::Write {
        operation,
        ids,
        query,
        body,
    })
}

async fn dispatch(command: &str, flags: &Flags, credential: &str) -> Result<String, String> {
    match plan(command, flags)? {
        Plan::Write {
            operation,
            ids,
            query,
            body,
        } => {
            let result = execute_write(
                operation,
                &ids,
                &query,
                body.as_ref(),
                credential,
                8 * 1024 * 1024,
                &CancellationToken::new(),
            )
            .await
            .map_err(error)?;
            scrub_write_response(&result, credential).map_err(|_| "REDACTION_FAILURE".into())
        }
        Plan::Upload { body, payload } => {
            execute_upload(
                WriteOperation::FilesUpload,
                &[],
                &[],
                &body,
                &payload,
                credential,
                &CancellationToken::new(),
            )
            .await
            .map_err(error)?;
            Ok("{}".into())
        }
    }
}

fn scrub_write_response(
    bytes: &[u8],
    credential: &str,
) -> Result<String, noko_redact::RedactionFailure> {
    let text = std::str::from_utf8(bytes).map_err(|_| noko_redact::RedactionFailure)?;
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    redactor.register_exact_secret(credential);
    if serde_json::from_str::<Value>(text).is_ok() {
        redactor.scrub_json_response(text)
    } else {
        redactor.scrub_response(text)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn every_writer_command_has_a_local_dispatch_path() {
        for command in [
            "document create",
            "document batch-update",
            "spreadsheet create",
            "spreadsheet batch-update",
            "sheet copy-to",
            "values append",
            "values update",
            "values clear",
            "values batch-update",
            "values batch-clear",
            "values batch-clear-by-data-filter",
            "values batch-update-by-data-filter",
            "folders create",
            "files upload",
            "files copy",
            "files rename",
            "files move",
            "files trash",
            "files untrash",
            "files delete",
            "permissions create",
            "permissions update",
            "permissions delete",
            "comments create",
            "comments update",
            "comments delete",
            "replies create",
            "replies update",
            "replies delete",
            "revisions update",
        ] {
            assert_eq!(
                dispatch(command, &Flags::new(), "synthetic").await,
                Err("INVALID_ARGUMENT".into()),
                "{command}"
            );
        }
        assert_eq!(
            dispatch("files replace-content", &Flags::new(), "synthetic").await,
            Err("COMMAND_UNAVAILABLE".into())
        );
    }

    #[tokio::test]
    async fn writer_safeguards_fail_before_transport() {
        for command in [
            "files upload",
            "files copy",
            "files rename",
            "files move",
            "files trash",
            "files untrash",
            "files delete",
            "permissions create",
            "permissions update",
            "permissions delete",
            "comments update",
            "comments delete",
            "replies update",
            "replies delete",
            "revisions update",
        ] {
            assert_eq!(
                dispatch(command, &Flags::new(), "synthetic").await,
                Err("INVALID_ARGUMENT".into()),
                "{command}"
            );
        }
        assert_eq!(
            dispatch("files replace-content", &Flags::new(), "synthetic").await,
            Err("COMMAND_UNAVAILABLE".into())
        );
        let mut broad = Flags::new();
        broad.insert("type".into(), Some("anyone".into()));
        assert_eq!(
            dispatch("permissions create", &broad, "synthetic").await,
            Err("INVALID_ARGUMENT".into())
        );
        for command in [
            "files rename",
            "files move",
            "files trash",
            "files untrash",
            "files delete",
        ] {
            let flags = Flags::from([
                ("file-id".into(), Some("id".into())),
                ("confirm-file-id".into(), Some("id".into())),
                ("expected-modified-time".into(), Some("time".into())),
            ]);
            assert_eq!(
                dispatch(command, &flags, "synthetic").await,
                Err("COMMAND_UNAVAILABLE".into())
            );
        }
        for command in ["permissions update", "permissions delete"] {
            let flags = Flags::from([
                ("permission-id".into(), Some("id".into())),
                ("confirm-permission-id".into(), Some("id".into())),
                ("expected-role".into(), Some("reader".into())),
            ]);
            assert_eq!(
                dispatch(command, &flags, "synthetic").await,
                Err("COMMAND_UNAVAILABLE".into())
            );
        }
    }

    #[tokio::test]
    async fn spreadsheet_confirmation_is_required_before_transport() {
        let mut flags = Flags::new();
        flags.insert("spreadsheet-id".into(), Some("synthetic".into()));
        flags.insert("confirm-spreadsheet-id".into(), Some("different".into()));
        assert_eq!(
            dispatch("spreadsheet batch-update", &flags, "synthetic").await,
            Err("INVALID_ARGUMENT".into())
        );
    }
}

#[cfg(test)]
#[path = "writer_plan_tests.rs"]
mod writer_plan_tests;
