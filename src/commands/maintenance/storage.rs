//! Guarded SQLite compaction and deferred container maintenance.
use super::{Command, Composition, UsageError};
use std::path::PathBuf;

pub(super) fn validate(command: &Command) -> Result<(), UsageError> {
    if !command.positional.is_empty() {
        return Err(UsageError("storage takes no positional arguments".into()));
    }
    if command
        .value("output")
        .is_some_and(|v| !matches!(v, "json" | "text"))
    {
        return Err(UsageError("--output must be text or json".into()));
    }
    if command.operation == "compact" {
        for key in [
            "max-batch",
            "abandoned-after-hours",
            "results-max-age-days",
            "results-max-total-bytes",
            "messages-max-age-days",
            "messages-max-total-bytes",
        ] {
            if command.value(key).is_some() {
                return Err(UsageError(format!(
                    "--{key} is not supported by storage compact"
                )));
            }
        }
    }
    Ok(())
}

pub(super) fn run(command: &Command, ctx: &Composition) -> Result<(), String> {
    if command.operation == "container" {
        return Err(super::runtime_error(
            "storage container is unavailable: container storage maintenance is deferred to IMPL-11",
        ));
    }
    let roots: Vec<PathBuf> = [
        ("session-store", "sessions"),
        ("memory-root", "memory"),
        ("kv-root", "kv"),
        ("cache-root", "cache"),
    ]
    .into_iter()
    .map(|(option, default)| {
        command
            .value(option)
            .map_or_else(|| ctx.app_root.join(default), PathBuf::from)
    })
    .collect();
    let plan = noko_retention::compact::plan(&roots).map_err(super::runtime_error)?;
    let report = if command.options.contains_key("apply") {
        let stores = noko_retention::compact::apply(
            &plan,
            command.options.contains_key("allow-live-vacuum"),
        )
        .map_err(super::runtime_error)?;
        serde_json::json!({"applied": true, "stores": stores})
    } else {
        serde_json::json!({"applied": false, "stores": plan})
    };
    if command.value("output") == Some("text") {
        println!(
            "Compaction {}",
            if command.options.contains_key("apply") {
                "applied"
            } else {
                "plan"
            }
        );
        if let Some(stores) = report["stores"].as_array() {
            for store in stores {
                let path = store["path"].as_str().unwrap_or("?");
                if command.options.contains_key("apply") {
                    println!(
                        "{path}: {} -> {} bytes",
                        store["bytes_before"], store["bytes_after"]
                    );
                } else {
                    println!(
                        "{path}: {} bytes, {} reclaimable",
                        store["bytes"], store["reclaimable_bytes"]
                    );
                }
            }
        }
    } else {
        println!("{report}");
    }
    Ok(())
}
