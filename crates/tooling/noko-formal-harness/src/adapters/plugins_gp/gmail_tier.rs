use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_plugin_gmail_core::{self as gmail, GmailMode, GmailOpKind};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Google.GmailTier",
        function: "linkedCrates",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "modeAllows",
        }),
    },
    AdapterEntry {
        module: "Plugins.Google.GmailTier",
        function: "requiredCrate",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "modeAllows",
        }),
    },
    AdapterEntry {
        module: "Plugins.Google.GmailTier",
        function: "modeAllows",
        kind: AdapterKind::Direct { call: mode_allows },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailTier",
        function: "PreflightOutcome.exitCode",
        kind: AdapterKind::Direct { call: exit_code },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailTier",
        function: "preflightDecision",
        kind: AdapterKind::Relational {
            call: preflight,
            relation: |_, actual, expected| actual == expected,
            why: "A synthetic GraphQL catalog and policy exercise production prepare before comparing its outcome.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailTier",
        function: "isTerminalCause",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "mutationRetryDecision",
        }),
    },
    AdapterEntry {
        module: "Plugins.Google.GmailTier",
        function: "writeFailedBeforeConnection",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "mutationRetryDecision",
        }),
    },
    AdapterEntry {
        module: "Plugins.Google.GmailTier",
        function: "mutationRetryDecision",
        kind: AdapterKind::Direct { call: mutation },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailTier",
        function: "recoverTxn",
        kind: AdapterKind::Relational {
            call: recover_txn,
            relation: |_, actual, expected| actual == expected,
            why: "Abstract phases are represented by constructed journal states on a private temporary filesystem.",
        },
    },
];

fn kind(v: &Value) -> Result<&str, AdapterError> {
    v["kind"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("kind".into()))
}

#[cfg(unix)]
pub(super) fn read_outcome(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gmail_read::digest::{
        AttachmentRoot, DisabledPdfOcrClient, MAX_ATTACHMENT_READ_BYTES, PdfOcrClient,
    };
    use std::{cell::Cell, os::unix::fs::symlink};
    struct Ocr(Cell<usize>);
    impl PdfOcrClient for Ocr {
        fn configured(&self) -> bool {
            true
        }
        fn recognize(&self, _: &[u8]) -> Result<String, String> {
            self.0.set(self.0.get() + 1);
            Ok("recognized".to_owned())
        }
    }
    let scenario = v["scenario"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("scenario".into()))?;
    let error = |e: &dyn std::fmt::Display| AdapterError::Rust(e.to_string());
    let dir = tempfile::tempdir().map_err(|e| error(&e))?;
    let base = dir.path().canonicalize().map_err(|e| error(&e))?;
    let root_path = base.join("root");
    let outside = base.join("outside");
    std::fs::create_dir(&root_path).map_err(|e| error(&e))?;
    std::fs::create_dir(&outside).map_err(|e| error(&e))?;
    let root = AttachmentRoot::open(&root_path).map_err(|e| error(&e))?;
    let ocr = DisabledPdfOcrClient;
    let outcome = match scenario {
        "normal" => {
            let path = root_path.join("mail.txt");
            let result = root
                .materialize_and_inspect(&path, "mail.txt", "text/plain", b"hello", &ocr)
                .map_err(|e| error(&e))?;
            let inspected = root
                .inspect(Some(&path), "mail.txt", "text/plain", &ocr)
                .map_err(|e| error(&e))?;
            if result.status != "text_preview"
                || inspected.status != "text_preview"
                || std::fs::read(&path).map_err(|e| error(&e))? != b"hello"
            {
                return Err(AdapterError::Rust(
                    "materialized attachment did not remain inside root".into(),
                ));
            }
            "inspected"
        }
        "symlink" | "outside" => {
            let marker = outside.join("mail.txt");
            std::fs::write(&marker, b"original").map_err(|e| error(&e))?;
            let path = if scenario == "symlink" {
                let link = root_path.join("link");
                symlink(&outside, &link).map_err(|e| error(&e))?;
                link.join("mail.txt")
            } else {
                marker.clone()
            };
            if root
                .inspect(Some(&path), "mail.txt", "text/plain", &ocr)
                .is_ok()
                || root
                    .materialize_and_inspect(&path, "mail.txt", "text/plain", b"changed", &ocr)
                    .is_ok()
                || std::fs::read(marker).map_err(|e| error(&e))? != b"original"
            {
                return Err(AdapterError::Rust(
                    "attachment escaped its authorized root".into(),
                ));
            }
            "rejected"
        }
        "oversizedPdf" => {
            let path = root_path.join("mail.pdf");
            let bytes = vec![0; MAX_ATTACHMENT_READ_BYTES as usize + 1];
            let pdf_ocr = Ocr(Cell::new(0));
            let materialized = root
                .materialize_and_inspect(&path, "mail.pdf", "application/pdf", &bytes, &pdf_ocr)
                .map_err(|e| error(&e))?;
            if materialized.status != "skipped_too_large" || path.exists() || pdf_ocr.0.get() != 0 {
                return Err(AdapterError::Rust(
                    "oversized PDF was materialized or analyzed".into(),
                ));
            }
            std::fs::write(&path, &bytes).map_err(|e| error(&e))?;
            let inspected = root
                .inspect(Some(&path), "mail.pdf", "application/pdf", &pdf_ocr)
                .map_err(|e| error(&e))?;
            if inspected.status != "skipped_too_large" || pdf_ocr.0.get() != 0 {
                return Err(AdapterError::Rust("oversized PDF was analyzed".into()));
            }
            "skipped_too_large"
        }
        _ => "invalid",
    };
    Ok(json!(outcome))
}

#[cfg(not(unix))]
pub(super) fn read_outcome(_: &Value) -> Result<Value, AdapterError> {
    Err(AdapterError::Domain(
        "read containment fixture requires Unix symlinks".into(),
    ))
}

#[cfg(unix)]
fn recover_txn(v: &Value) -> Result<Value, AdapterError> {
    use noko_fsafe::Root;
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    let s = &v["s"];
    let operation = kind(&s["op"])?;
    if !["replace", "revoke"].contains(&operation) {
        return Err(AdapterError::Decode("op".into()));
    }
    let phase = kind(&s["phase"])?;
    let live = kind(&s["live"])?;
    if !["old", "new", "absent"].contains(&live) {
        return Err(AdapterError::Decode("live".into()));
    }
    let alternate = !s["backup"].is_null();
    let journal_phase = match phase {
        "idle" => None,
        "staged" => Some(0),
        "journaled" => Some(1),
        "applied" => Some(2),
        "cleaned" => Some(3),
        _ => return Err(AdapterError::Decode("phase".into())),
    };
    let error = |e: &dyn std::fmt::Display| AdapterError::Rust(e.to_string());
    let dir = tempfile::tempdir().map_err(|e| error(&e))?;
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
        .map_err(|e| error(&e))?;
    let lock_path = dir.path().join("locks");
    std::fs::create_dir(&lock_path).map_err(|e| error(&e))?;
    std::fs::set_permissions(&lock_path, std::fs::Permissions::from_mode(0o700))
        .map_err(|e| error(&e))?;
    let token = dir.path().join("token");
    if journal_phase.is_some() || live != "absent" {
        let initial = if journal_phase.is_none() && live == "new" {
            b"new"
        } else {
            b"old"
        };
        std::fs::write(&token, initial).map_err(|e| error(&e))?;
        std::fs::set_permissions(&token, std::fs::Permissions::from_mode(0o600))
            .map_err(|e| error(&e))?;
    }
    if let Some(p) = journal_phase {
        let old = std::fs::metadata(&token).map_err(|e| error(&e))?;
        let stage = dir.path().join(".token.new");
        let quarantine = dir.path().join(".token.old");
        let mut new_identity = None;
        if operation == "replace" && p >= 1 {
            std::fs::write(&stage, b"new").map_err(|e| error(&e))?;
            std::fs::set_permissions(&stage, std::fs::Permissions::from_mode(0o600))
                .map_err(|e| error(&e))?;
            let metadata = std::fs::metadata(&stage).map_err(|e| error(&e))?;
            new_identity = Some((metadata.dev(), metadata.ino()));
        } else if p == 0 && alternate {
            std::fs::write(&stage, b"partial").map_err(|e| error(&e))?;
            std::fs::set_permissions(&stage, std::fs::Permissions::from_mode(0o600))
                .map_err(|e| error(&e))?;
        }
        if p >= 2 || (p == 1 && alternate) {
            std::fs::rename(&token, &quarantine).map_err(|e| error(&e))?;
        }
        if p >= 3 || (p == 2 && alternate) {
            if operation == "replace" {
                std::fs::rename(&stage, &token).map_err(|e| error(&e))?;
            }
            if p >= 3 {
                std::fs::remove_file(&quarantine).map_err(|e| error(&e))?;
            }
        }
        let journal = json!({"replace": operation == "replace", "phase": p,
            "dev": old.dev(), "ino": old.ino(),
            "new_dev": new_identity.map(|id| id.0), "new_ino": new_identity.map(|id| id.1)});
        let path = dir.path().join(".token.journal");
        std::fs::write(&path, serde_json::to_vec(&journal).map_err(|e| error(&e))?)
            .map_err(|e| error(&e))?;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))
            .map_err(|e| error(&e))?;
    }
    let canonical_root = dir.path().canonicalize().map_err(|e| error(&e))?;
    let root = Root::open(&canonical_root, true, None).map_err(|e| error(&e))?;
    let locks = root.open_dir("locks").map_err(|e| error(&e))?;
    let store =
        gmail::token_store::TokenStore::new(root, locks, "token", None).map_err(|e| error(&e))?;
    store.recover().map_err(|e| error(&e))?;
    let before = std::fs::read(&token);
    store.recover().map_err(|e| error(&e))?;
    let after = std::fs::read(&token);
    let classify = |r: std::io::Result<Vec<u8>>| match r {
        Ok(bytes) if bytes == b"old" => Ok("old"),
        Ok(bytes) if bytes == b"new" => Ok("new"),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok("absent"),
        _ => Err(AdapterError::Rust("unexpected token contents".into())),
    };
    let observed = classify(before)?;
    if classify(after)? != observed {
        return Err(AdapterError::Rust("recovery was not idempotent".into()));
    }
    Ok(
        json!({"op": variant(operation), "phase": variant("idle"), "live": variant(observed), "backup": null}),
    )
}

#[cfg(not(unix))]
fn recover_txn(_: &Value) -> Result<Value, AdapterError> {
    Err(AdapterError::Domain(
        "token recovery requires Unix filesystem permissions".into(),
    ))
}
fn mode(v: &Value) -> Result<GmailMode, AdapterError> {
    Ok(match kind(v)? {
        "reader" => GmailMode::Reader,
        "draft" => GmailMode::Draft,
        "sender" => GmailMode::Sender,
        "threads" => GmailMode::Threads,
        "messageBox" => GmailMode::MessageBox,
        _ => return Err(AdapterError::Decode("mode".into())),
    })
}
fn op(v: &Value) -> Result<GmailOpKind, AdapterError> {
    Ok(match kind(v)? {
        "readQuery" => GmailOpKind::ReadQuery,
        "collectDigest" => GmailOpKind::CollectDigest,
        "draftMut" => GmailOpKind::DraftMutation,
        "sendMut" => GmailOpKind::SendMutation,
        "mailboxMut" => GmailOpKind::MailboxMutation,
        "ingestMut" => GmailOpKind::IngestMutation,
        _ => return Err(AdapterError::Decode("op".into())),
    })
}
fn variant(s: &str) -> Value {
    json!({"kind":s,"fields":{}})
}
fn num(v: &Value) -> Result<usize, AdapterError> {
    crate::canon::decode_u64(v)
        .map_err(|_| AdapterError::Decode("number".into()))?
        .try_into()
        .map_err(|_| AdapterError::Domain("number".into()))
}
fn mode_allows(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(gmail::mode_allows(mode(&v["m"])?, op(&v["op"])?)))
}
fn exit_code(v: &Value) -> Result<Value, AdapterError> {
    use gmail::PreflightOutcome::*;
    let x = match kind(&v["a"])? {
        "ok" => Ok,
        "validationError" => ValidationError,
        "capabilityDenied" => CapabilityDenied,
        "resourceLimit" => ResourceLimit,
        _ => return Err(AdapterError::Decode("outcome".into())),
    };
    std::result::Result::Ok(json!(x.exit_code().to_string()))
}
fn preflight(v: &Value) -> Result<Value, AdapterError> {
    use noko_tool_kit::catalog::{Catalog, Operation, OperationKind, TypeRef};
    let ops = v["rootOps"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("rootOps".into()))?
        .iter()
        .map(op)
        .collect::<Result<Vec<_>, _>>()?;
    let syntax = v["syntaxValid"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("syntaxValid".into()))?;
    let mut policy = gmail::preflight::RootPolicy::new();
    let mut operations = Vec::new();
    let mut fields = Vec::new();
    for (index, op) in ops.iter().copied().enumerate() {
        let name = format!("field{index}");
        policy.insert((OperationKind::Query, name.clone()), op);
        operations.push(Operation {
            name: name.clone(),
            kind: OperationKind::Query,
            description: None,
            args: vec![],
            result_type: Some(TypeRef::Named("String".into())),
        });
        fields.push(name);
    }
    if fields.is_empty() {
        policy.insert(
            (OperationKind::Query, "empty".into()),
            GmailOpKind::ReadQuery,
        );
        operations.push(Operation {
            name: "empty".into(),
            kind: OperationKind::Query,
            description: None,
            args: vec![],
            result_type: Some(TypeRef::Named("String".into())),
        });
        fields.push("empty".into());
    }
    let catalog = Catalog {
        provider: "gmail".into(),
        tier: "full".into(),
        types: vec![],
        operations,
    };
    let source = if syntax {
        format!("{{ {} }}", fields.join(" "))
    } else {
        "{".into()
    };
    let estimate = num(&v["estimatedRequests"])?;
    let outcome = gmail::preflight::prepare(
        &source,
        serde_json::Map::new(),
        &catalog,
        &policy,
        mode(&v["mode"])?,
        |_, _| Ok(estimate),
    );
    Ok(variant(match outcome {
        Ok(prepared) if prepared.estimated_requests() == estimate => "ok",
        Ok(_) => {
            return Err(AdapterError::Rust(
                "preflight changed the estimated request budget".into(),
            ));
        }
        Err(error) if error.code == "CAPABILITY_DENIED" => "capabilityDenied",
        Err(error) if error.code == "RESOURCE_LIMIT" => "resourceLimit",
        Err(_) => "validationError",
    }))
}
fn mutation(v: &Value) -> Result<Value, AdapterError> {
    use gmail::{MutationDecision as D, TransportCause as C};
    use noko_httpx::Stage;
    let f = &v["f"];
    let stage = match f["stage"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("stage".into()))?
    {
        "none" => Stage::None,
        "dns" => Stage::Dns,
        "connect" => Stage::Connect,
        "tls" => Stage::Tls,
        "requestWriting" => Stage::RequestWriting,
        "requestWritten" => Stage::RequestWritten,
        "response" => Stage::Response,
        _ => return Err(AdapterError::Decode("stage".into())),
    };
    if f["stage"] != f["lastStage"] {
        return Err(AdapterError::Domain("stage must equal lastStage".into()));
    }
    let cause = match kind(&v["cause"])? {
        "noSuchHost" => C::NoSuchHost,
        "dnsTemporary" => C::DnsTemporary,
        "connectionRefused" => C::ConnectionRefused,
        "networkUnreachable" => C::NetworkUnreachable,
        "canceled" => C::Canceled,
        "timeout" => C::Timeout,
        "reset" => C::Reset,
        "other" => C::Other,
        _ => return Err(AdapterError::Decode("cause".into())),
    };
    let status = if f["status"].is_null() {
        None
    } else {
        Some(u16::try_from(num(&f["status"])?).map_err(|_| AdapterError::Domain("status".into()))?)
    };
    let written = f["bytesWritten"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("bytesWritten".into()))?;
    let rate = v["isRateLimit403"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("rate".into()))?;
    let retry = if v["retryAfterSec"].is_null() {
        None
    } else {
        Some(
            crate::canon::decode_u64(&v["retryAfterSec"])
                .map_err(|_| AdapterError::Decode("retryAfterSec".into()))?,
        )
    };
    let failure = gmail::MutationFailure {
        status,
        not_dispatched: status.is_none() && !written && stage <= Stage::Tls,
        observed_stage: stage,
        cause,
        rate_limit_403: rate,
        retry_after_seconds: retry,
    };
    Ok(variant(
        match gmail::mutation_retry_decision(failure, num(&v["attempt"])?, num(&v["maxRetries"])?) {
            D::Retry => "retry",
            D::Stop => "stop",
            D::OutcomeUnknown => "outcomeUnknown",
        },
    ))
}
