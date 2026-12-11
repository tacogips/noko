use super::*;

#[test]
fn writer_plans_construct_requests_for_all_commands() {
    use WriteOperation::*;
    let cases = [
        ("document create", DocumentCreate, "POST", "/v1/documents"),
        (
            "document batch-update",
            DocumentBatchUpdate,
            "POST",
            "/v1/documents/doc:batchUpdate",
        ),
        (
            "spreadsheet create",
            SpreadsheetCreate,
            "POST",
            "/v4/spreadsheets",
        ),
        (
            "spreadsheet batch-update",
            SpreadsheetBatchUpdate,
            "POST",
            "/v4/spreadsheets/book:batchUpdate",
        ),
        (
            "sheet copy-to",
            SheetCopyTo,
            "POST",
            "/v4/spreadsheets/book/sheets/sheet:copyTo",
        ),
        (
            "values append",
            ValuesAppend,
            "POST",
            "/v4/spreadsheets/book/values/A1:append",
        ),
        (
            "values update",
            ValuesUpdate,
            "PUT",
            "/v4/spreadsheets/book/values/A1",
        ),
        (
            "values clear",
            ValuesClear,
            "POST",
            "/v4/spreadsheets/book/values/A1:clear",
        ),
        (
            "values batch-update",
            ValuesBatchUpdate,
            "POST",
            "/v4/spreadsheets/book/values:batchUpdate",
        ),
        (
            "values batch-clear",
            ValuesBatchClear,
            "POST",
            "/v4/spreadsheets/book/values:batchClear",
        ),
        (
            "values batch-clear-by-data-filter",
            ValuesBatchClearByDataFilter,
            "POST",
            "/v4/spreadsheets/book/values:batchClearByDataFilter",
        ),
        (
            "values batch-update-by-data-filter",
            ValuesBatchUpdateByDataFilter,
            "POST",
            "/v4/spreadsheets/book/values:batchUpdateByDataFilter",
        ),
        ("folders create", FoldersCreate, "POST", "/drive/v3/files"),
        ("files copy", FilesCopy, "POST", "/drive/v3/files/file/copy"),
        ("files rename", FilesRename, "PATCH", "/drive/v3/files/file"),
        ("files move", FilesMove, "PATCH", "/drive/v3/files/file"),
        ("files trash", FilesTrash, "PATCH", "/drive/v3/files/file"),
        (
            "files untrash",
            FilesUntrash,
            "PATCH",
            "/drive/v3/files/file",
        ),
        (
            "files delete",
            FilesDelete,
            "DELETE",
            "/drive/v3/files/file",
        ),
        (
            "permissions create",
            PermissionsCreate,
            "POST",
            "/drive/v3/files/file/permissions",
        ),
        (
            "permissions update",
            PermissionsUpdate,
            "PATCH",
            "/drive/v3/files/file/permissions/perm",
        ),
        (
            "permissions delete",
            PermissionsDelete,
            "DELETE",
            "/drive/v3/files/file/permissions/perm",
        ),
        (
            "comments create",
            CommentsCreate,
            "POST",
            "/drive/v3/files/file/comments",
        ),
        (
            "comments update",
            CommentsUpdate,
            "PATCH",
            "/drive/v3/files/file/comments/comment",
        ),
        (
            "comments delete",
            CommentsDelete,
            "DELETE",
            "/drive/v3/files/file/comments/comment",
        ),
        (
            "replies create",
            RepliesCreate,
            "POST",
            "/drive/v3/files/file/comments/comment/replies",
        ),
        (
            "replies update",
            RepliesUpdate,
            "PATCH",
            "/drive/v3/files/file/comments/comment/replies/reply",
        ),
        (
            "replies delete",
            RepliesDelete,
            "DELETE",
            "/drive/v3/files/file/comments/comment/replies/reply",
        ),
        (
            "revisions update",
            RevisionsUpdate,
            "PATCH",
            "/drive/v3/files/file/revisions/revision",
        ),
    ];
    let base = [
        ("title", "title"),
        ("document-id", "doc"),
        ("spreadsheet-id", "book"),
        ("confirm-spreadsheet-id", "book"),
        ("sheet-id", "sheet"),
        ("destination-spreadsheet-id", "dest"),
        ("range", "A1"),
        ("confirm-range", "A1"),
        ("name", "name"),
        ("parent-id", "parent"),
        ("file-id", "file"),
        ("confirm-file-id", "file"),
        ("add-parents", "new"),
        ("remove-parents", "old"),
        ("permission-id", "perm"),
        ("confirm-permission-id", "perm"),
        ("type", "user"),
        ("role", "writer"),
        ("email", "user@example.invalid"),
        ("domain", "example.invalid"),
        ("comment-id", "comment"),
        ("confirm-comment-id", "comment"),
        ("reply-id", "reply"),
        ("confirm-reply-id", "reply"),
        ("revision-id", "revision"),
        ("confirm-revision-id", "revision"),
        ("content", "hello"),
        ("major-dimension", "COLUMNS"),
    ];
    for (command, expected, method, path) in cases {
        let mut flags: Flags = base
            .iter()
            .map(|(k, v)| ((*k).into(), Some((*v).into())))
            .collect();
        for flag in [
            "confirm-clear",
            "acknowledge-permanent-delete",
            "keep-forever",
            "publish",
        ] {
            flags.insert(flag.into(), None);
        }
        if command == "document batch-update" {
            flags.insert("text".into(), Some("hello".into()));
        } else if matches!(command, "values append" | "values update") {
            flags.insert("values".into(), Some("[[1,2]]".into()));
            flags.insert("value-input-option".into(), Some("RAW".into()));
        } else if command == "spreadsheet batch-update" {
            flags.insert(
                "json".into(),
                Some("{\"requests\":[{\"addSheet\":{}}]}".into()),
            );
        } else if command.contains("batch-") {
            flags.insert("json".into(), Some("{}".into()));
        }
        let Plan::Write {
            operation,
            ids,
            query,
            body,
        } = plan(command, &flags).unwrap_or_else(|e| panic!("{command}: {e}"))
        else {
            panic!("{command}: upload")
        };
        assert_eq!(operation, expected, "{command}");
        let (actual_method, url, bytes) = operation
            .request(&ids, &query, body.as_ref())
            .unwrap_or_else(|e| panic!("{command}: {e:?}"));
        assert_eq!(actual_method.as_str(), method, "{command}");
        assert_eq!(url.path(), path, "{command}");
        if matches!(command, "values append" | "values update") {
            assert_eq!(url.query(), Some("valueInputOption=RAW"));
        } else if command != "files move" {
            assert_eq!(url.query(), None, "{command}");
        }
        if command == "files move" {
            assert!(
                url.query_pairs()
                    .any(|(k, v)| k == "addParents" && v == "new")
            );
            assert!(
                url.query_pairs()
                    .any(|(k, v)| k == "removeParents" && v == "old")
            );
        }
        let actual: Option<Value> = if bytes.is_empty() {
            None
        } else {
            Some(serde_json::from_slice(&bytes).unwrap())
        };
        match command {
            "document batch-update" => assert_eq!(
                actual,
                Some(
                    json!({"requests":[{"insertText":{"text":"hello","endOfSegmentLocation":{}}}]})
                )
            ),
            "values append" | "values update" => assert_eq!(
                actual,
                Some(json!({"values":[[1,2]],"majorDimension":"COLUMNS"}))
            ),
            "permissions create" => assert_eq!(
                actual,
                Some(
                    json!({"type":"user","role":"writer","emailAddress":"user@example.invalid","domain":"example.invalid"})
                )
            ),
            "revisions update" => {
                assert_eq!(actual, Some(json!({"keepForever":true,"published":true})))
            }
            "document create" => assert_eq!(actual, Some(json!({"title":"title"}))),
            "spreadsheet create" => {
                assert_eq!(actual, Some(json!({"properties":{"title":"title"}})))
            }
            "sheet copy-to" => assert_eq!(actual, Some(json!({"destinationSpreadsheetId":"dest"}))),
            "folders create" => assert_eq!(
                actual,
                Some(
                    json!({"name":"name", "parents":["parent"], "mimeType":"application/vnd.google-apps.folder"})
                )
            ),
            "files copy" => assert_eq!(actual, Some(json!({"name":"name", "parents":["parent"]}))),
            "files rename" => assert_eq!(actual, Some(json!({"name":"name"}))),
            "permissions update" => assert_eq!(actual, Some(json!({"role":"writer"}))),
            "comments create" | "comments update" | "replies create" | "replies update" => {
                assert_eq!(actual, Some(json!({"content":"hello"})))
            }
            "files trash" => assert_eq!(actual, Some(json!({"trashed":true}))),
            "files untrash" => assert_eq!(actual, Some(json!({"trashed":false}))),
            _ => {
                if let Some(body) = body
                    && command != "folders create"
                {
                    assert_eq!(actual, Some(body), "{command}");
                }
            }
        }
    }
}

#[test]
fn input_flags_are_mutually_exclusive_and_values_are_two_dimensional() {
    let flags = Flags::from([
        ("text".into(), Some("hello".into())),
        ("json".into(), Some("{}".into())),
    ]);
    assert_eq!(input(&flags), Err("INVALID_ARGUMENT".into()));
    let flags = Flags::from([("values".into(), Some("[1,2]".into()))]);
    assert_eq!(input(&flags), Err("INVALID_ARGUMENT".into()));
}

#[test]
fn upload_plan_constructs_metadata_request_and_reads_payload() {
    let dir = std::env::temp_dir()
        .canonicalize()
        .unwrap()
        .join(format!("noko-upload-plan-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("payload");
    std::fs::write(&path, b"synthetic").unwrap();
    let flags = Flags::from([
        ("name".into(), Some("file".into())),
        ("parent-id".into(), Some("parent".into())),
        ("mime-type".into(), Some("text/plain".into())),
        ("input".into(), Some(path.to_string_lossy().into_owned())),
    ]);
    let Plan::Upload { body, payload } = plan("files upload", &flags).unwrap() else {
        panic!("expected upload")
    };
    assert_eq!(payload, b"synthetic");
    assert_eq!(
        body,
        json!({"name":"file", "parents":["parent"], "mimeType":"text/plain"})
    );
    let (method, url, bytes) = WriteOperation::FilesUpload
        .request(&[], &[], Some(&body))
        .unwrap();
    assert_eq!(method.as_str(), "POST");
    assert_eq!(url.path(), "/upload/drive/v3/files");
    assert_eq!(url.query(), Some("uploadType=resumable"));
    assert_eq!(serde_json::from_slice::<Value>(&bytes).unwrap(), body);
    std::fs::remove_dir_all(dir).unwrap();
}
