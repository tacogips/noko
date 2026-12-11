use http::header;
use noko_plugin_gdocs_write::{
    WriteOperation as Op, authenticated_request, execute_request, execute_request_with,
};
use serde_json::json;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path, query_param},
};

struct Case {
    operation: Op,
    ids: &'static [&'static str],
    method: &'static str,
    path: &'static str,
    scope: &'static str,
    body: bool,
}

const DOCS: &str = "https://www.googleapis.com/auth/documents";
const SHEETS: &str = "https://www.googleapis.com/auth/spreadsheets";
const DRIVE: &str = "https://www.googleapis.com/auth/drive.file";

fn fixture_body(op: Op) -> serde_json::Value {
    match op {
        Op::DocumentBatchUpdate => json!({"requests":[{"insertText":{}}]}),
        Op::SpreadsheetBatchUpdate => json!({"requests":[{"addSheet":{}}]}),
        Op::FilesRename => json!({"name":"synthetic"}),
        Op::FilesMove => json!({}),
        _ => json!({"fixture":"synthetic"}),
    }
}

fn fixture_query(op: Op) -> Vec<(&'static str, &'static str)> {
    let mut query = vec![("fields", "id")];
    if op == Op::FilesMove {
        query.push(("addParents", "parent"));
    }
    query
}

fn cases() -> Vec<Case> {
    use Op::*;
    vec![
        Case {
            operation: DocumentCreate,
            ids: &[],
            method: "POST",
            path: "/v1/documents",
            scope: DOCS,
            body: true,
        },
        Case {
            operation: DocumentBatchUpdate,
            ids: &["doc"],
            method: "POST",
            path: "/v1/documents/doc:batchUpdate",
            scope: DOCS,
            body: true,
        },
        Case {
            operation: SpreadsheetCreate,
            ids: &[],
            method: "POST",
            path: "/v4/spreadsheets",
            scope: SHEETS,
            body: true,
        },
        Case {
            operation: SpreadsheetBatchUpdate,
            ids: &["book"],
            method: "POST",
            path: "/v4/spreadsheets/book:batchUpdate",
            scope: SHEETS,
            body: true,
        },
        Case {
            operation: SheetCopyTo,
            ids: &["book", "7"],
            method: "POST",
            path: "/v4/spreadsheets/book/sheets/7:copyTo",
            scope: SHEETS,
            body: true,
        },
        Case {
            operation: ValuesAppend,
            ids: &["book", "A1:B2"],
            method: "POST",
            path: "/v4/spreadsheets/book/values/A1:B2:append",
            scope: SHEETS,
            body: true,
        },
        Case {
            operation: ValuesUpdate,
            ids: &["book", "A1:B2"],
            method: "PUT",
            path: "/v4/spreadsheets/book/values/A1:B2",
            scope: SHEETS,
            body: true,
        },
        Case {
            operation: ValuesClear,
            ids: &["book", "A1:B2"],
            method: "POST",
            path: "/v4/spreadsheets/book/values/A1:B2:clear",
            scope: SHEETS,
            body: true,
        },
        Case {
            operation: ValuesBatchUpdate,
            ids: &["book"],
            method: "POST",
            path: "/v4/spreadsheets/book/values:batchUpdate",
            scope: SHEETS,
            body: true,
        },
        Case {
            operation: ValuesBatchClear,
            ids: &["book"],
            method: "POST",
            path: "/v4/spreadsheets/book/values:batchClear",
            scope: SHEETS,
            body: true,
        },
        Case {
            operation: ValuesBatchClearByDataFilter,
            ids: &["book"],
            method: "POST",
            path: "/v4/spreadsheets/book/values:batchClearByDataFilter",
            scope: SHEETS,
            body: true,
        },
        Case {
            operation: ValuesBatchUpdateByDataFilter,
            ids: &["book"],
            method: "POST",
            path: "/v4/spreadsheets/book/values:batchUpdateByDataFilter",
            scope: SHEETS,
            body: true,
        },
        Case {
            operation: FoldersCreate,
            ids: &[],
            method: "POST",
            path: "/drive/v3/files",
            scope: DRIVE,
            body: true,
        },
        Case {
            operation: FilesCopy,
            ids: &["file"],
            method: "POST",
            path: "/drive/v3/files/file/copy",
            scope: DRIVE,
            body: true,
        },
        Case {
            operation: FilesRename,
            ids: &["file"],
            method: "PATCH",
            path: "/drive/v3/files/file",
            scope: DRIVE,
            body: true,
        },
        Case {
            operation: FilesMove,
            ids: &["file"],
            method: "PATCH",
            path: "/drive/v3/files/file",
            scope: DRIVE,
            body: true,
        },
        Case {
            operation: FilesTrash,
            ids: &["file"],
            method: "PATCH",
            path: "/drive/v3/files/file",
            scope: DRIVE,
            body: false,
        },
        Case {
            operation: FilesUntrash,
            ids: &["file"],
            method: "PATCH",
            path: "/drive/v3/files/file",
            scope: DRIVE,
            body: false,
        },
        Case {
            operation: FilesDelete,
            ids: &["file"],
            method: "DELETE",
            path: "/drive/v3/files/file",
            scope: DRIVE,
            body: false,
        },
        Case {
            operation: PermissionsCreate,
            ids: &["file"],
            method: "POST",
            path: "/drive/v3/files/file/permissions",
            scope: DRIVE,
            body: true,
        },
        Case {
            operation: PermissionsUpdate,
            ids: &["file", "perm"],
            method: "PATCH",
            path: "/drive/v3/files/file/permissions/perm",
            scope: DRIVE,
            body: true,
        },
        Case {
            operation: PermissionsDelete,
            ids: &["file", "perm"],
            method: "DELETE",
            path: "/drive/v3/files/file/permissions/perm",
            scope: DRIVE,
            body: false,
        },
        Case {
            operation: CommentsCreate,
            ids: &["file"],
            method: "POST",
            path: "/drive/v3/files/file/comments",
            scope: DRIVE,
            body: true,
        },
        Case {
            operation: CommentsUpdate,
            ids: &["file", "comment"],
            method: "PATCH",
            path: "/drive/v3/files/file/comments/comment",
            scope: DRIVE,
            body: true,
        },
        Case {
            operation: CommentsDelete,
            ids: &["file", "comment"],
            method: "DELETE",
            path: "/drive/v3/files/file/comments/comment",
            scope: DRIVE,
            body: false,
        },
        Case {
            operation: RepliesCreate,
            ids: &["file", "comment"],
            method: "POST",
            path: "/drive/v3/files/file/comments/comment/replies",
            scope: DRIVE,
            body: true,
        },
        Case {
            operation: RepliesUpdate,
            ids: &["file", "comment", "reply"],
            method: "PATCH",
            path: "/drive/v3/files/file/comments/comment/replies/reply",
            scope: DRIVE,
            body: true,
        },
        Case {
            operation: RepliesDelete,
            ids: &["file", "comment", "reply"],
            method: "DELETE",
            path: "/drive/v3/files/file/comments/comment/replies/reply",
            scope: DRIVE,
            body: false,
        },
        Case {
            operation: RevisionsUpdate,
            ids: &["file", "revision"],
            method: "PATCH",
            path: "/drive/v3/files/file/revisions/revision",
            scope: DRIVE,
            body: true,
        },
    ]
}

#[tokio::test]
async fn writer_operations_send_expected_loopback_contracts() {
    let server = MockServer::start().await;
    for case in cases() {
        let body = fixture_body(case.operation);
        let supplied = case.body.then_some(&body);
        let mut req = authenticated_request(
            case.operation,
            case.ids,
            &fixture_query(case.operation),
            supplied,
            "synthetic-token",
        )
        .expect("valid request");
        assert_eq!(case.operation.scope(), case.scope);
        assert_eq!(req.method().as_str(), case.method);
        assert_eq!(req.uri().path(), case.path);
        assert_eq!(req.uri().scheme_str(), Some("https"));
        let expected_host = match case.scope {
            DOCS => "docs.googleapis.com",
            SHEETS => "sheets.googleapis.com",
            _ => "www.googleapis.com",
        };
        assert_eq!(req.uri().host(), Some(expected_host));
        assert_eq!(req.headers()[header::CONTENT_TYPE], "application/json");
        assert!(req.headers()[header::AUTHORIZATION].is_sensitive());
        let target = req.uri().path_and_query().unwrap();
        *req.uri_mut() = format!("{}{target}", server.uri()).parse().unwrap();
        let mock = Mock::given(method(case.method))
            .and(path(case.path))
            .and(query_param("fields", "id"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"id": "fixture"})))
            .expect(1)
            .mount_as_scoped(&server)
            .await;
        let client = noko_plugin_gdocs_core::transport(Default::default());
        execute_request_with(&client, req, 4096, &CancellationToken::new())
            .await
            .expect("mock success");
        let requests = server.received_requests().await.unwrap();
        let received = requests.last().unwrap();
        assert_eq!(
            received
                .headers
                .get("authorization")
                .unwrap()
                .to_str()
                .unwrap(),
            "Bearer synthetic-token"
        );
        let expected = match case.operation {
            Op::FoldersCreate => Some(
                json!({"fixture":"synthetic", "mimeType":"application/vnd.google-apps.folder"}),
            ),
            Op::FilesTrash => Some(json!({"trashed":true})),
            Op::FilesUntrash => Some(json!({"trashed":false})),
            _ if case.body => Some(body),
            _ => None,
        };
        if let Some(expected) = expected {
            assert_eq!(
                serde_json::from_slice::<serde_json::Value>(&received.body).unwrap(),
                expected
            );
        } else {
            assert!(received.body.is_empty());
        }
        drop(mock);
    }
}

#[tokio::test]
async fn provider_failure_is_terminal_and_does_not_expose_secrets() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1/documents"))
        .respond_with(ResponseTemplate::new(503).set_body_string("synthetic-provider-secret"))
        .expect(1)
        .mount(&server)
        .await;
    let body = json!({"title": "synthetic"});
    let mut req =
        authenticated_request(Op::DocumentCreate, &[], &[], Some(&body), "synthetic-token")
            .unwrap();
    let target = req.uri().path_and_query().unwrap();
    *req.uri_mut() = format!("{}{target}", server.uri()).parse().unwrap();
    let error = execute_request(req, 4096, &CancellationToken::new())
        .await
        .unwrap_err();
    let rendered = format!("{error:?} {error}");
    assert!(!rendered.contains("synthetic-provider-secret"));
    assert!(!rendered.contains("synthetic-token"));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn each_operation_classifies_provider_errors_without_replaying() {
    use http::StatusCode;
    use noko_plugin_gdocs_write::WriteError;
    let server = MockServer::start().await;
    for case in cases() {
        for status in [400, 429, 503] {
            let body = fixture_body(case.operation);
            let mut request = authenticated_request(
                case.operation,
                case.ids,
                &fixture_query(case.operation),
                case.body.then_some(&body),
                "synthetic-token",
            )
            .unwrap();
            let target = request.uri().path_and_query().unwrap();
            *request.uri_mut() = format!("{}{target}", server.uri()).parse().unwrap();
            let mock = Mock::given(method(case.method))
                .and(path(case.path))
                .respond_with(
                    ResponseTemplate::new(status).set_body_string("synthetic-provider-secret"),
                )
                .expect(1)
                .mount_as_scoped(&server)
                .await;
            let error = execute_request(request, 4096, &CancellationToken::new())
                .await
                .unwrap_err();
            if status == 400 || status == 429 {
                assert!(matches!(
                    error,
                    WriteError::Provider(s) if s == StatusCode::from_u16(status).unwrap()
                ));
            } else {
                assert!(matches!(error, WriteError::OutcomeUnknown));
            }
            let rendered = format!("{error:?} {error}");
            assert!(!rendered.contains("synthetic-provider-secret"));
            assert!(!rendered.contains("synthetic-token"));
            drop(mock);
        }
    }
}

#[test]
fn invalid_ids_and_oversized_requests_are_rejected() {
    use noko_plugin_gdocs_write::{MAX_REQUEST_BYTES, WriteError};
    assert!(matches!(
        Op::FilesDelete.request(&[".."], &[], None),
        Err(WriteError::InvalidRequest)
    ));
    assert!(matches!(
        Op::FilesDelete.request(&["bad\nname"], &[], None),
        Err(WriteError::InvalidRequest)
    ));
    let large = json!({"text": "x".repeat(MAX_REQUEST_BYTES)});
    assert!(matches!(
        Op::DocumentCreate.request(&[], &[], Some(&large)),
        Err(WriteError::InputTooLarge)
    ));
}

#[test]
fn batch_kinds_and_drive_mutations_are_restricted() {
    for (operation, good, bad) in [
        (Op::DocumentBatchUpdate, "insertText", "addSheet"),
        (Op::SpreadsheetBatchUpdate, "addSheet", "insertText"),
    ] {
        let valid = json!({"requests": [{good: {}}]});
        let invalid = json!({"requests": [{bad: {}}]});
        assert!(
            operation
                .request(&["valid_id-1"], &[], Some(&valid))
                .is_ok()
        );
        assert!(
            operation
                .request(&["valid_id-1"], &[], Some(&invalid))
                .is_err()
        );
        assert!(operation.request(&["bad/id"], &[], Some(&valid)).is_err());
    }
    assert!(
        Op::FilesRename
            .request(&["file"], &[], Some(&json!({"name":"ok", "trashed":true})))
            .is_err()
    );
    assert!(
        Op::FilesMove
            .request(&["file"], &[], Some(&json!({})))
            .is_err()
    );
    assert!(
        Op::FilesMove
            .request(
                &["file"],
                &[("addParents", "parent")],
                Some(&json!({"trashed":true}))
            )
            .is_err()
    );
    assert!(
        Op::FilesMove
            .request(&["file"], &[("addParents", "parent")], Some(&json!({})))
            .is_ok()
    );
}

#[tokio::test]
async fn upload_initiation_contracts_and_write_entrypoint_fail_closed() {
    use noko_plugin_gdocs_write::{WriteError, execute_upload, execute_write};
    let server = MockServer::start().await;
    for (op, ids, verb, target) in [
        (Op::FilesUpload, &[][..], "POST", "/upload/drive/v3/files"),
        (
            Op::FilesReplaceContent,
            &["file"][..],
            "PATCH",
            "/upload/drive/v3/files/file",
        ),
    ] {
        let metadata = json!({"name":"synthetic-file"});
        let mut req = authenticated_request(
            op,
            ids,
            &[("fields", "id")],
            Some(&metadata),
            "synthetic-token",
        )
        .unwrap();
        assert_eq!(op.scope(), DRIVE);
        assert_eq!(req.uri().host(), Some("www.googleapis.com"));
        assert_eq!(req.method().as_str(), verb);
        assert_eq!(req.uri().path(), target);
        let path_and_query = req.uri().path_and_query().unwrap();
        *req.uri_mut() = format!("{}{path_and_query}", server.uri()).parse().unwrap();
        let mock = Mock::given(method(verb))
            .and(path(target))
            .and(query_param("uploadType", "resumable"))
            .and(query_param("fields", "id"))
            .respond_with(ResponseTemplate::new(200).insert_header(
                "location",
                "https://upload.googleapis.com/synthetic-session",
            ))
            .expect(1)
            .mount_as_scoped(&server)
            .await;
        execute_request(req, 4096, &CancellationToken::new())
            .await
            .unwrap();
        let requests = server.received_requests().await.unwrap();
        let received = requests.last().unwrap();
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&received.body).unwrap(),
            metadata
        );
        assert_eq!(
            received
                .headers
                .get("authorization")
                .unwrap()
                .to_str()
                .unwrap(),
            "Bearer synthetic-token"
        );
        drop(mock);
        assert!(matches!(
            execute_write(
                op,
                ids,
                &[],
                Some(&metadata),
                "synthetic-token",
                4096,
                &CancellationToken::new()
            )
            .await,
            Err(WriteError::InvalidRequest)
        ));
        assert!(matches!(
            execute_upload(
                op,
                ids,
                &[],
                &metadata,
                &[],
                "synthetic-token",
                &CancellationToken::new()
            )
            .await,
            Err(WriteError::InvalidRequest)
        ));
        assert!(matches!(
            op.request(ids, &[("uploadType", "media")], Some(&metadata)),
            Err(WriteError::InvalidRequest)
        ));
    }
}
