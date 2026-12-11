//! Production-backed Gmail mailbox classification adapters.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_plugin_gmail_core::context::{GmailCallContext, GmailPath};
use serde_json::{Value, json};
use std::{
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio_util::sync::CancellationToken;
use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Google.GmailMailbox",
        function: "malformedPlannerRejected",
        kind: AdapterKind::Direct {
            call: malformed_planner_rejected,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMailbox",
        function: "readPathAccepted",
        kind: AdapterKind::Relational {
            call: read_path_accepted,
            relation: |_, actual, expected| actual == expected,
            why: "Generated paths are materialized and inspected inside an isolated filesystem root.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMailbox",
        function: "fixedGetAccepted",
        kind: AdapterKind::Relational {
            call: fixed_get_accepted,
            relation: |_, actual, expected| actual == expected,
            why: "Exercises the public loopback GET path with its fixed 32 MiB response limit.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMailbox",
        function: "confirmedLabelPolicy",
        kind: AdapterKind::Direct {
            call: confirmed_label_policy,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMailbox",
        function: "ingestFileOutcome",
        kind: AdapterKind::Direct {
            call: ingest_file_outcome,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMailbox",
        function: "readOutcome",
        kind: AdapterKind::Relational {
            call: super::gmail_tier::read_outcome,
            relation: |_, actual, expected| actual == expected,
            why: "Observes bounded read behavior using isolated filesystem fixtures.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMailbox",
        function: "planMailboxAccepted",
        kind: AdapterKind::Direct {
            call: plan_mailbox_accepted,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMailbox",
        function: "planLabel",
        kind: AdapterKind::Direct { call: plan_label },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMailbox",
        function: "ingestIdsAccepted",
        kind: AdapterKind::Direct {
            call: ingest_ids_accepted,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMailbox",
        function: "confirm",
        kind: AdapterKind::Direct { call: confirm },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMailbox",
        function: "rateLimited403",
        kind: AdapterKind::Direct { call: rate_limited },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMailbox",
        function: "systemLabel",
        kind: AdapterKind::Direct { call: system_label },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMailbox",
        function: "canDeleteLabel",
        kind: AdapterKind::Direct {
            call: can_delete_label,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMailbox",
        function: "validIds",
        kind: AdapterKind::Direct { call: valid_ids },
    },
];

fn malformed_planner_rejected(args: &Value) -> Result<Value, AdapterError> {
    let kind = args["kind"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("kind".into()))?;
    let input = args["args"]
        .as_object()
        .ok_or_else(|| AdapterError::Decode("args".into()))?;
    let rejected = match kind {
        "mailboxId" | "mailboxIds" | "mailboxLabels" => {
            let operation = match kind {
                "mailboxId" => "trashMessage",
                "mailboxIds" => "batchDeleteMessages",
                _ => "modifyMessageLabels",
            };
            let plan = noko_plugin_gmail_mailbox::plan_mailbox_mutation(operation, input);
            let segments = noko_plugin_gmail_mailbox::formal_hooks::plan_segments(operation, input);
            if plan.is_ok() != segments.is_ok() {
                return Err(AdapterError::Rust("mailbox planners disagree".into()));
            }
            plan.is_err()
        }
        "ingestFile" | "ingestThread" | "ingestLabels" => {
            noko_plugin_gmail_ingest::plan_ingest_mutation(
                "insertMessage",
                input,
                Some(&MemoryReader),
            )
            .is_err()
        }
        _ => return Err(AdapterError::Decode("kind".into())),
    };
    Ok(json!(rejected))
}

#[cfg(unix)]
fn read_path_accepted(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gmail_read::digest::{AttachmentRoot, PdfOcrClient};
    use std::os::unix::fs::symlink;
    struct Ocr;
    impl PdfOcrClient for Ocr {
        fn configured(&self) -> bool {
            true
        }
        fn recognize(&self, _: &[u8]) -> Result<String, String> {
            Ok("recognized".into())
        }
    }
    let err = |e: &dyn std::fmt::Display| AdapterError::Rust(e.to_string());
    let components = args["components"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("components".into()))?;
    let links = args["symlinks"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("symlinks".into()))?;
    let absolute = args["absolute"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("absolute".into()))?;
    let pdf = args["isPdf"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("isPdf".into()))?;
    let size = args["size"]
        .as_str()
        .and_then(|x| x.parse::<usize>().ok())
        .filter(|x| *x <= 15_000_001)
        .ok_or_else(|| AdapterError::Decode("size".into()))?;
    if components.is_empty() || links.len() != components.len() {
        return Err(AdapterError::Decode("path shape".into()));
    }
    let dir = tempfile::tempdir().map_err(|e| err(&e))?;
    let base = dir.path().canonicalize().map_err(|e| err(&e))?;
    let root_path = base.join("root");
    let outside = base.join("outside");
    std::fs::create_dir(&root_path).map_err(|e| err(&e))?;
    std::fs::create_dir(&outside).map_err(|e| err(&e))?;
    let root = AttachmentRoot::open(&root_path).map_err(|e| err(&e))?;
    let mut path = if absolute {
        outside.clone()
    } else {
        root_path.clone()
    };
    for (index, component) in components.iter().enumerate() {
        let component = component
            .as_str()
            .ok_or_else(|| AdapterError::Decode("component".into()))?;
        path.push(component);
        if index + 1 < components.len() && component != ".." {
            if links[index].as_bool() == Some(true) {
                symlink(&outside, &path).map_err(|e| err(&e))?;
                break;
            }
            std::fs::create_dir(&path).map_err(|e| err(&e))?;
        }
    }
    // A link points to an external directory. Add a leaf without traversing it while setting up.
    if path
        .symlink_metadata()
        .is_ok_and(|m| m.file_type().is_symlink())
    {
        path.push("mail.pdf");
    }
    let bytes = vec![b'x'; size];
    let (name, mime) = if pdf {
        ("mail.pdf", "application/pdf")
    } else {
        ("mail.txt", "text/plain")
    };
    let materialized = root.materialize_and_inspect(&path, name, mime, &bytes, &Ocr);
    let accepted = match materialized {
        Ok(ref result) if result.status != "skipped_too_large" => {
            let inspected = root
                .inspect(Some(&path), name, mime, &Ocr)
                .map_err(|e| err(&e))?;
            if inspected.status == "skipped_too_large" {
                return Err(AdapterError::Rust(
                    "inspection disagrees with materialization".into(),
                ));
            }
            true
        }
        Ok(_) => {
            if path.exists() {
                return Err(AdapterError::Rust(
                    "oversized attachment was written".into(),
                ));
            }
            false
        }
        Err(_) => {
            if root.inspect(Some(&path), name, mime, &Ocr).is_ok() {
                return Err(AdapterError::Rust(
                    "inspection accepted rejected path".into(),
                ));
            }
            false
        }
    };
    Ok(json!(accepted))
}

#[cfg(not(unix))]
fn read_path_accepted(_: &Value) -> Result<Value, AdapterError> {
    Err(AdapterError::Domain(
        "read containment fixture requires Unix symlinks".into(),
    ))
}

fn fixed_get_accepted(args: &Value) -> Result<Value, AdapterError> {
    const LIMIT: usize = 32 * 1024 * 1024;
    let length = args["length"]
        .as_str()
        .and_then(|value| value.parse::<usize>().ok())
        .filter(|length| (2..=LIMIT + 1).contains(length))
        .ok_or_else(|| AdapterError::Decode("length outside generated domain".into()))?;
    let cancelled = args["cancelled"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("cancelled".into()))?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| AdapterError::Rust(error.to_string()))?;
    runtime.block_on(async move {
        let server = MockServer::start().await;
        let mut body = vec![b' '; length];
        body[..2].copy_from_slice(b"{}");
        Mock::given(method("GET"))
            .respond_with(ResponseTemplate::new(200).set_body_bytes(body))
            .mount(&server)
            .await;
        let cancel = CancellationToken::new();
        if cancelled {
            cancel.cancel();
        }
        let context = GmailCallContext::with_loopback(
            &server.uri(),
            Duration::from_secs(30),
            "synthetic".into(),
            cancel,
            0,
        )
        .map_err(|error| AdapterError::Rust(format!("{error:?}")))?;
        let path =
            GmailPath::new("profile").map_err(|error| AdapterError::Rust(format!("{error:?}")))?;
        Ok(json!(context.get_json(&path, &[]).await.is_ok()))
    })
}

fn plan_mailbox_accepted(args: &Value) -> Result<Value, AdapterError> {
    let operation = args["operation"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("operation".into()))?;
    let id = id_arg(args)?;
    let ids = args["ids"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("ids".into()))?;
    let add = args["add"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("add".into()))?;
    let remove = args["remove"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("remove".into()))?;
    if !ids.iter().chain(add).chain(remove).all(Value::is_string) {
        return Err(AdapterError::Decode("identifier list".into()));
    }
    let confirmed = args["confirmed"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("confirmed".into()))?;
    let input = json!({"id":id, "ids":ids, "addLabelIds":add, "removeLabelIds":remove, "confirm":confirmed, "label":{}});
    let map = input
        .as_object()
        .ok_or_else(|| AdapterError::Decode("arguments".into()))?;
    let segmented = noko_plugin_gmail_mailbox::formal_hooks::plan_segments(operation, map);
    let plan = noko_plugin_gmail_mailbox::plan_mailbox_mutation(operation, map);
    match (&segmented, &plan) {
        (Ok((method, segments, body)), Ok((public_method, path, public_body)))
            if method == public_method && &segments.join("/") == path && body == public_body => {}
        (Err(_), Err(_)) => {}
        _ => {
            return Err(AdapterError::Rust(
                "mailbox planner paths or bodies disagree".into(),
            ));
        }
    }
    Ok(json!(plan.is_ok()))
}

fn plan_label(args: &Value) -> Result<Value, AdapterError> {
    let id = id_arg(args)?;
    let update = args["update"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("update".into()))?;
    let input = json!({"id": id, "label": {}});
    let map = input
        .as_object()
        .ok_or_else(|| AdapterError::Decode("args".into()))?;
    let operation = if update { "updateLabel" } else { "deleteLabel" };
    let segments = noko_plugin_gmail_mailbox::formal_hooks::plan_segments(operation, map);
    let plan = noko_plugin_gmail_mailbox::plan_mailbox_mutation(operation, map);
    if segments.is_ok() != plan.is_ok() {
        return Err(AdapterError::Rust("mailbox planners disagree".into()));
    }
    Ok(json!(plan.is_ok()))
}

fn confirmed_label_policy(args: &Value) -> Result<Value, AdapterError> {
    let id = id_arg(args)?;
    let update = args["update"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("update".into()))?;
    let confirmed = args["confirmed"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("confirmed".into()))?;
    let input = json!({"id": id, "label": {}, "confirm": confirmed});
    let map = input
        .as_object()
        .ok_or_else(|| AdapterError::Decode("args".into()))?;
    let operation = if update { "updateLabel" } else { "deleteLabel" };
    let segments = noko_plugin_gmail_mailbox::formal_hooks::plan_segments(operation, map);
    let plan = noko_plugin_gmail_mailbox::plan_mailbox_mutation(operation, map);
    match (&segments, &plan) {
        (Ok((method, path, body)), Ok((public_method, public_path, public_body)))
            if method == public_method && &path.join("/") == public_path && body == public_body => {
        }
        (Err(_), Err(_)) => {}
        _ => return Err(AdapterError::Rust("mailbox planners disagree".into())),
    }
    Ok(json!(plan.is_ok()))
}

struct MemoryReader;
impl noko_plugin_gmail_ingest::ConfinedReader for MemoryReader {
    fn read(
        &self,
        _path: &std::path::Path,
        _max_bytes: usize,
    ) -> Result<Vec<u8>, noko_plugin_gmail_core::context::GmailCallError> {
        Ok(b"Subject: test\r\n\r\nbody".to_vec())
    }
}

struct SizedReader {
    length: usize,
    separator: bool,
}
impl noko_plugin_gmail_ingest::ConfinedReader for SizedReader {
    fn read(
        &self,
        _path: &std::path::Path,
        max_bytes: usize,
    ) -> Result<Vec<u8>, noko_plugin_gmail_core::context::GmailCallError> {
        if self.length > max_bytes {
            return Err(noko_plugin_gmail_core::context::GmailCallError::InvalidArgument);
        }
        let mut bytes = vec![b'x'; self.length];
        if self.separator && self.length >= 4 {
            bytes[..4].copy_from_slice(b"\r\n\r\n");
        }
        Ok(bytes)
    }
}

fn ingest_file_outcome(args: &Value) -> Result<Value, AdapterError> {
    let operation = args["operation"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("operation".into()))?;
    let thread = args
        .get("thread")
        .ok_or_else(|| AdapterError::Decode("thread".into()))?;
    if !thread.is_null() && !thread.is_string() {
        return Err(AdapterError::Decode("thread".into()));
    }
    let labels = args["labels"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("labels".into()))?;
    if !labels.iter().all(Value::is_string) {
        return Err(AdapterError::Decode("labels".into()));
    }
    let length = args["length"]
        .as_str()
        .and_then(|s| s.parse::<usize>().ok())
        .ok_or_else(|| AdapterError::Decode("length".into()))?;
    let separator = args["separator"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("separator".into()))?;
    let input = json!({"threadId":thread,"labelIds":labels,"filePath":"message.eml"});
    let map = input
        .as_object()
        .ok_or_else(|| AdapterError::Decode("args".into()))?;
    let result = noko_plugin_gmail_ingest::plan_ingest_mutation(
        operation,
        map,
        Some(&SizedReader { length, separator }),
    );
    Ok(json!(match result {
        Ok(plan) if plan.upload => "upload",
        Ok(_) => "json",
        Err(_) => "rejected",
    }))
}

fn ingest_ids_accepted(args: &Value) -> Result<Value, AdapterError> {
    let thread = args
        .get("thread")
        .ok_or_else(|| AdapterError::Decode("thread".into()))?;
    if !thread.is_null() && !thread.is_string() {
        return Err(AdapterError::Decode("thread".into()));
    }
    let labels = args["labels"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("labels".into()))?;
    if !labels.iter().all(Value::is_string) {
        return Err(AdapterError::Decode("labels".into()));
    }
    let input = json!({"threadId": thread, "labelIds": labels, "filePath": "message.eml"});
    let map = input
        .as_object()
        .ok_or_else(|| AdapterError::Decode("args".into()))?;
    Ok(json!(
        noko_plugin_gmail_ingest::plan_ingest_mutation("insertMessage", map, Some(&MemoryReader))
            .is_ok()
    ))
}

fn confirm(args: &Value) -> Result<Value, AdapterError> {
    let args = args
        .as_object()
        .ok_or_else(|| AdapterError::Decode("args".into()))?;
    let mut map = serde_json::Map::new();
    if let Some(value) = args.get("value") {
        map.insert("confirm".into(), value.clone());
    }
    Ok(json!(
        noko_plugin_gmail_mailbox::formal_hooks::confirm(&map).is_ok()
    ))
}

fn id_arg(args: &Value) -> Result<&str, AdapterError> {
    args["id"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("id".into()))
}

fn system_label(args: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_gmail_mailbox::formal_hooks::system_label(id_arg(args)?)
    ))
}

fn can_delete_label(args: &Value) -> Result<Value, AdapterError> {
    let args = json!({"id": id_arg(args)?});
    let args = args
        .as_object()
        .ok_or_else(|| AdapterError::Decode("args".into()))?;
    Ok(json!(
        noko_plugin_gmail_mailbox::plan_mailbox_mutation("deleteLabel", args).is_ok()
    ))
}

fn valid_ids(args: &Value) -> Result<Value, AdapterError> {
    let ids = args["ids"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("ids".into()))?;
    if !ids.iter().all(Value::is_string) {
        return Err(AdapterError::Decode("ids".into()));
    }
    let max = args["max"]
        .as_str()
        .and_then(|v| v.parse::<usize>().ok())
        .ok_or_else(|| AdapterError::Decode("max".into()))?;
    let required = args["required"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("required".into()))?;
    let map = json!({"ids": ids});
    let map = map
        .as_object()
        .ok_or_else(|| AdapterError::Decode("ids".into()))?;
    Ok(json!(
        noko_plugin_gmail_mailbox::formal_hooks::ids(map, "ids", max, required).is_ok()
    ))
}

fn rate_limited(args: &Value) -> Result<Value, AdapterError> {
    let reasons = args["reasons"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("reasons".into()))?;
    let errors = reasons
        .iter()
        .map(|reason| {
            reason
                .as_str()
                .map(|s| json!({"reason":s}))
                .ok_or_else(|| AdapterError::Decode("reason".into()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    runtime.block_on(async move {
        let server = MockServer::start().await;
        let count = Arc::new(AtomicUsize::new(0));
        let calls = Arc::clone(&count);
        Mock::given(method("POST"))
            .respond_with(move |_: &wiremock::Request| {
                if calls.fetch_add(1, Ordering::SeqCst) == 0 {
                    ResponseTemplate::new(403)
                        .insert_header("Retry-After", "0")
                        .set_body_json(json!({"error":{"errors": errors}}))
                } else {
                    ResponseTemplate::new(200).set_body_json(json!({"ok":true}))
                }
            })
            .mount(&server)
            .await;
        let ctx = GmailCallContext::with_loopback(
            &server.uri(),
            Duration::from_secs(5),
            "synthetic".into(),
            CancellationToken::new(),
            1,
        )
        .map_err(|e| AdapterError::Rust(format!("{e:?}")))?;
        let path = GmailPath::new("drafts").map_err(|e| AdapterError::Rust(format!("{e:?}")))?;
        let result = ctx.mutate_json(http::Method::POST, &path, None).await;
        match count.load(Ordering::SeqCst) {
            1 if result.is_err() => Ok(json!(false)),
            2 if result.is_ok() => Ok(json!(true)),
            _ => Err(AdapterError::Rust(
                "unexpected loopback mutation outcome".into(),
            )),
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    #[cfg(unix)]
    fn generated_read_paths_enforce_containment_and_pdf_bound() {
        for args in crate::r#gen::plugins_gp::gmail_mailbox::boundaries("readPathAccepted") {
            let expected = !args["absolute"].as_bool().unwrap()
                && !args["components"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|c| c == "..")
                && !args["symlinks"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|v| v == true)
                && (!args["isPdf"].as_bool().unwrap()
                    || args["size"].as_str().unwrap().parse::<usize>().unwrap() <= 15_000_000);
            assert_eq!(
                read_path_accepted(&args).unwrap(),
                json!(expected),
                "{args}"
            );
        }
    }
    #[test]
    fn generated_malformed_planner_arguments_are_rejected() {
        for args in crate::r#gen::plugins_gp::gmail_mailbox::boundaries("malformedPlannerRejected")
        {
            assert_eq!(
                malformed_planner_rejected(&args).unwrap(),
                json!(true),
                "{args}"
            );
        }
    }
    #[test]
    fn confirmed_label_policy_rejects_system_labels() {
        let entry = ENTRIES
            .iter()
            .find(|entry| entry.function == "confirmedLabelPolicy")
            .unwrap();
        let system = json!({"id":"INBOX", "update":true, "confirmed":true});
        let custom = json!({"id":"custom", "update":true, "confirmed":false});
        assert!(!crate::vectors::matches(entry, &system, &json!(true)).unwrap());
        assert!(crate::vectors::matches(entry, &system, &json!(false)).unwrap());
        assert!(crate::vectors::matches(entry, &custom, &json!(true)).unwrap());
        assert!(!crate::vectors::matches(entry, &custom, &json!(false)).unwrap());
    }
    #[test]
    fn planners_reject_malformed_arguments() {
        for (operation, input) in [
            ("trashMessage", json!({})),
            ("trashMessage", json!({"id": 42})),
            ("batchDeleteMessages", json!({"ids": [1], "confirm": true})),
            (
                "batchDeleteMessages",
                json!({"ids": "one", "confirm": true}),
            ),
            (
                "modifyMessageLabels",
                json!({"id": "one", "addLabelIds": [1]}),
            ),
        ] {
            let args = input.as_object().unwrap();
            assert!(noko_plugin_gmail_mailbox::plan_mailbox_mutation(operation, args).is_err());
            assert!(
                noko_plugin_gmail_mailbox::formal_hooks::plan_segments(operation, args).is_err()
            );
        }
        for input in [
            json!({"threadId": 7, "filePath": "message.eml"}),
            json!({"labelIds": [7], "filePath": "message.eml"}),
            json!({"labelIds": "INBOX", "filePath": "message.eml"}),
            json!({}),
            json!({"filePath": 7}),
        ] {
            assert!(
                noko_plugin_gmail_ingest::plan_ingest_mutation(
                    "insertMessage",
                    input.as_object().unwrap(),
                    Some(&MemoryReader)
                )
                .is_err()
            );
        }
    }

    #[test]
    fn bounded_get_rejects_unpinned_and_cancelled_requests() {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        runtime.block_on(async {
            let client =
                noko_plugin_gmail_core::client::GmailHttpClient::new(Duration::from_secs(5));
            let cancel = CancellationToken::new();
            assert!(
                client
                    .bounded_get("http://127.0.0.1/", http::HeaderMap::new(), 1, &cancel)
                    .await
                    .is_err()
            );
            cancel.cancel();
            assert!(
                client
                    .bounded_get(
                        "https://gmail.googleapis.com/",
                        http::HeaderMap::new(),
                        1,
                        &cancel
                    )
                    .await
                    .is_err()
            );
        });
    }

    #[test]
    fn public_get_enforces_response_limit_on_loopback() {
        const LIMIT: usize = 32 * 1024 * 1024;
        for (length, cancelled, expected) in [
            (2, false, true),
            (2, true, false),
            (LIMIT, false, true),
            (LIMIT + 1, false, false),
        ] {
            assert_eq!(
                fixed_get_accepted(&json!({"length": length.to_string(), "cancelled": cancelled}))
                    .unwrap(),
                json!(expected)
            );
        }
    }
    #[test]
    fn planner_handles_system_labels_and_ingest_identifiers() {
        for (id, update, confirmed, accepted) in [
            ("INBOX", true, false, false),
            ("INBOX", true, true, false),
            ("INBOX", false, false, false),
            ("INBOX", false, true, false),
            ("custom", true, false, true),
            ("custom", false, false, true),
        ] {
            assert_eq!(
                confirmed_label_policy(
                    &json!({"id": id, "update": update, "confirmed": confirmed})
                )
                .unwrap(),
                json!(accepted)
            );
        }
        assert_eq!(
            plan_label(&json!({"id":"INBOX", "update":true})).unwrap(),
            json!(false)
        );
        assert_eq!(
            plan_label(&json!({"id":"INBOX", "update":false})).unwrap(),
            json!(false)
        );
        assert_eq!(
            ingest_ids_accepted(&json!({"thread":"ok", "labels":["INBOX"]})).unwrap(),
            json!(true)
        );
        assert_eq!(
            ingest_ids_accepted(&json!({"thread":"a/b", "labels":[]})).unwrap(),
            json!(false)
        );
        assert_eq!(
            ingest_ids_accepted(&json!({"thread":null, "labels":[".."]})).unwrap(),
            json!(false)
        );
    }
    #[test]
    fn mailbox_batch_limits_and_label_overlap() {
        let ids = (0..1001).map(|n| format!("id{n}")).collect::<Vec<_>>();
        let args = |ids: &[String]| json!({"operation":"batchDeleteMessages","id":"one","ids":ids,"add":[],"remove":[],"confirmed":true});
        assert_eq!(
            plan_mailbox_accepted(&args(&ids[..1000])).unwrap(),
            json!(true)
        );
        assert_eq!(plan_mailbox_accepted(&args(&ids)).unwrap(), json!(false));
        assert_eq!(plan_mailbox_accepted(&json!({"operation":"modifyMessageLabels","id":"one","ids":[],"add":["same"],"remove":["same"],"confirmed":false})).unwrap(), json!(false));
    }
    #[test]
    fn ingest_reader_enforces_bounds_and_separator() {
        let args = |length: usize, separator| json!({"operation":"insertMessage","thread":null,"labels":[],"length":length.to_string(),"separator":separator});
        assert_eq!(ingest_file_outcome(&args(4, true)).unwrap(), json!("json"));
        assert_eq!(
            ingest_file_outcome(&args(4, false)).unwrap(),
            json!("rejected")
        );
        assert_eq!(
            ingest_file_outcome(&args(5 * 1024 * 1024 + 1, true)).unwrap(),
            json!("upload")
        );
        assert_eq!(
            ingest_file_outcome(&args(25 * 1024 * 1024 + 1, true)).unwrap(),
            json!("rejected")
        );
    }
    #[test]
    fn loopback_distinguishes_mixed_reasons() {
        for (reasons, expected) in [
            (vec![], false),
            (vec!["rateLimitExceeded"], true),
            (vec!["userRateLimitExceeded"], true),
            (vec!["rateLimitExceeded", "insufficientPermissions"], false),
        ] {
            assert_eq!(
                rate_limited(&json!({"reasons":reasons})).unwrap(),
                json!(expected)
            );
        }
    }
}
