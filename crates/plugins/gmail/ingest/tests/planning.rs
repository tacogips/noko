#![forbid(unsafe_code)]
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_plugin_gmail_core::context::GmailCallError;
use noko_plugin_gmail_ingest::{ConfinedReader, plan_ingest_mutation};
use serde_json::{Value, json};
use std::path::Path;

struct Reader(Vec<u8>);
impl ConfinedReader for Reader {
    fn read(&self, _: &Path, _: usize) -> Result<Vec<u8>, GmailCallError> {
        Ok(self.0.clone())
    }
}

#[test]
fn json_requests_include_exact_metadata_and_queries() {
    let raw = b"Subject: hello\r\n\r\nbody";
    for (name, action, extra) in [
        ("importMessage", "import", true),
        ("insertMessage", "insert", false),
    ] {
        let mut args = json!({"raw": URL_SAFE_NO_PAD.encode(raw), "threadId":"thread_1", "labelIds":["label-1"], "internalDateSource":"dateHeader", "deleted":true}).as_object().unwrap().clone();
        let mut query = vec![("internalDateSource", "dateHeader")];
        if extra {
            args.insert("neverMarkSpam".into(), json!(true));
            args.insert("processForCalendar".into(), json!(false));
            query.extend([("neverMarkSpam", "true"), ("processForCalendar", "false")]);
        }
        query.push(("deleted", "true"));
        let plan = plan_ingest_mutation(name, &args, None).unwrap();
        assert_eq!(plan.action, action);
        assert_eq!(plan.query, query);
        assert!(!plan.upload);
        assert_eq!(plan.content_type, "application/json");
        let body: Value = serde_json::from_slice(&plan.body).unwrap();
        assert_eq!(
            body,
            json!({"raw": URL_SAFE_NO_PAD.encode(raw), "threadId":"thread_1", "labelIds":["label-1"]})
        );
        assert_eq!(
            URL_SAFE_NO_PAD
                .decode(body["raw"].as_str().unwrap())
                .unwrap(),
            raw
        );
    }
}

#[test]
fn threshold_and_resumable_metadata() {
    let mut bytes = b"Subject: large\r\n\r\n".to_vec();
    bytes.resize(5 * 1024 * 1024, b'x');
    let args = json!({"filePath":"message.eml", "threadId":"thread", "labelIds":["label"]})
        .as_object()
        .unwrap()
        .clone();
    let plan = plan_ingest_mutation("insertMessage", &args, Some(&Reader(bytes.clone()))).unwrap();
    assert!(!plan.upload);
    let body: Value = serde_json::from_slice(&plan.body).unwrap();
    assert_eq!(
        URL_SAFE_NO_PAD
            .decode(body["raw"].as_str().unwrap())
            .unwrap(),
        bytes
    );
    bytes.push(b'x');
    let plan = plan_ingest_mutation("insertMessage", &args, Some(&Reader(bytes.clone()))).unwrap();
    assert!(plan.upload);
    assert_eq!(plan.query, [("uploadType", "resumable")]);
    assert_eq!(plan.content_type, "message/rfc822");
    assert_eq!(
        plan.metadata,
        Some(json!({"threadId":"thread", "labelIds":["label"]}))
    );
    assert_eq!(plan.body, bytes);
}

#[test]
fn invalid_inputs_fail_before_dispatch() {
    let raw = URL_SAFE_NO_PAD.encode(b"Subject: test\r\n\r\nbody");
    for key in ["neverMarkSpam", "processForCalendar"] {
        let mut args = json!({"raw":raw}).as_object().unwrap().clone();
        args.insert(key.into(), json!(true));
        assert!(matches!(
            plan_ingest_mutation("insertMessage", &args, None),
            Err(GmailCallError::InvalidArgument)
        ));
    }
    for id in [
        "",
        "abc/trash",
        "abc/attachments/x",
        "a?b",
        "a#b",
        "%2f",
        "..",
    ] {
        for key in ["threadId", "labelIds"] {
            let mut args = json!({"raw":raw}).as_object().unwrap().clone();
            args.insert(
                key.into(),
                if key == "threadId" {
                    json!(id)
                } else {
                    json!([id])
                },
            );
            assert!(matches!(
                plan_ingest_mutation("importMessage", &args, None),
                Err(GmailCallError::InvalidArgument)
            ));
        }
    }
    let args = json!({"filePath":"message.eml"})
        .as_object()
        .unwrap()
        .clone();
    for bytes in [b"invalid".to_vec(), vec![b'x'; 25 * 1024 * 1024 + 1]] {
        assert!(matches!(
            plan_ingest_mutation("insertMessage", &args, Some(&Reader(bytes))),
            Err(GmailCallError::InvalidArgument)
        ));
    }
}
