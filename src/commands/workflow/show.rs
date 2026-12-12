//! Display a workflow stored in the SQLite catalog (`noko workflow show`).
#![forbid(unsafe_code)]

use std::{future::Future, pin::Pin};

use noko_cliargs::{Scanner, Token};
use noko_store_sqlite::workflows::PackageScope;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::{Composition, session_store::LocalSessionStore},
};

use super::db_helpers::{check_removed_flag, load_visible_db_snapshot, parse_package_scope};

struct Show {
    id: String,
    compact: bool,
    scope: Option<PackageScope>,
    output: String,
}

pub(super) fn parse(argv: &[String]) -> Parsed {
    let mut scan = Scanner::new(argv);
    let mut id = None;
    let mut compact = false;
    let mut scope = None;
    let mut output = "text".to_owned();

    while let Some(token) = scan.next_token() {
        match token {
            Token::Positional(value) if id.is_none() => id = Some(value),
            Token::LongFlag(flag) => {
                check_removed_flag(&flag)?;
                if flag == "compact" {
                    compact = true;
                    continue;
                }
                let value = scan
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                match flag.as_str() {
                    "scope" => scope = parse_package_scope(&value)?,
                    "output" if matches!(value.as_str(), "text" | "json") => output = value,
                    "output" => return Err(UsageError("invalid output format".into())),
                    _ => return Err(UsageError(format!("unsupported option --{flag}"))),
                }
            }
            _ => return Err(UsageError("invalid workflow show arguments".into())),
        }
    }

    Ok(Box::new(Show {
        id: id.ok_or_else(|| UsageError("missing workflow id".into()))?,
        compact,
        scope,
        output,
    }))
}

pub(super) fn render_show_output(
    record: &noko_store_sqlite::workflows::WorkflowRecord,
    compact: bool,
    output: &str,
) -> Result<String, String> {
    if output == "json" {
        let definition: Value =
            serde_json::from_str(&record.definition_json).map_err(|e| e.to_string())?;
        let payloads: Value =
            serde_json::from_str(&record.payloads_json).map_err(|e| e.to_string())?;
        let payload = json!({
            "id": record.id,
            "digest": record.digest,
            "sourceKind": record.source_kind.as_str(),
            "sourceScope": record.source_scope.map(|s| s.as_str()),
            "sourceStoreRoot": record.source_store_root,
            "sourcePackage": record.source_package,
            "active": record.active,
            "revision": record.revision,
            "updatedAt": record.updated_at,
            "definition": definition,
            "payloads": payloads,
        });
        return serde_json::to_string(&payload).map_err(|e| e.to_string());
    }
    if compact {
        return Ok(record.definition_json.clone());
    }
    let definition: Value =
        serde_json::from_str(&record.definition_json).map_err(|e| e.to_string())?;
    serde_json::to_string_pretty(&definition).map_err(|e| e.to_string())
}

impl Invocation for Show {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let store = match LocalSessionStore::open_configured(ctx) {
                Ok(store) => store,
                Err(err) => {
                    eprintln!("{err}");
                    return ExitStatus::Failure;
                }
            };
            let snapshot = match load_visible_db_snapshot(ctx, &store, &self.id, self.scope, true) {
                Ok(snapshot) => snapshot,
                Err(err) => {
                    eprintln!("{err}");
                    return ExitStatus::Failure;
                }
            };
            match render_show_output(&snapshot.record, self.compact, &self.output) {
                Ok(rendered) => {
                    println!("{rendered}");
                    ExitStatus::Success
                }
                Err(err) => {
                    eprintln!("{err}");
                    ExitStatus::Failure
                }
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_store_sqlite::workflows::{WorkflowRecord, WorkflowSourceKind};

    fn sample_record() -> WorkflowRecord {
        let def = serde_json::json!({
            "id": "demo",
            "nodes": [{"id": "n1", "kind": "agent"}],
            "steps": [{"id": "s1", "nodeId": "n1"}]
        })
        .to_string();
        WorkflowRecord {
            id: "demo".into(),
            definition_json: def,
            payloads_json: "{}".into(),
            digest: "0".repeat(64),
            source_kind: WorkflowSourceKind::User,
            source_scope: None,
            source_store_root: None,
            source_package: None,
            source_package_version: None,
            active: true,
            revision: 1,
            created_at: "2026-01-01T00:00:00Z".into(),
            updated_at: "2026-01-01T00:00:00Z".into(),
        }
    }

    #[test]
    fn show_pretty_prints_by_default_and_compact_prints_verbatim() {
        let rec = sample_record();
        let pretty = render_show_output(&rec, false, "text").unwrap();
        assert!(pretty.contains('\n'), "default show must pretty-print");

        let compact = render_show_output(&rec, true, "text").unwrap();
        assert_eq!(compact, rec.definition_json);
        assert!(
            !compact.contains('\n'),
            "compact show must have no newlines"
        );

        let json_out = render_show_output(&rec, false, "json").unwrap();
        let parsed: Value = serde_json::from_str(&json_out).unwrap();
        assert_eq!(parsed["id"], "demo");
        assert_eq!(parsed["sourceKind"], "user");
        assert_eq!(parsed["active"], true);
        assert_eq!(parsed["revision"], 1);
        assert!(parsed["definition"].is_object());
        assert!(parsed["payloads"].is_object());
    }

    #[test]
    fn show_rejects_removed_flags() {
        for flag in [
            "--workflow-definition-dir",
            "--session-store",
            "--mutable",
            "--exclude-mutable",
        ] {
            let argv = vec!["demo".into(), flag.into(), "x".into()];
            assert!(parse(&argv).is_err(), "{flag} must be rejected");
        }
    }
}
