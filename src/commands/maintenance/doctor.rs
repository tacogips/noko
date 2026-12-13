//! Read-only environment diagnostics.
use super::{Command, Composition};
use crate::composition::{config::ConfigAdmission, execution::resolve::lockfile_root_for};
use noko_sandbox::ContainerRegistryStore;
use noko_sqlitex::turso::params;
use noko_store_sqlite::workflows::PackageScope;
use std::path::Path;

pub(super) fn run(command: &Command, ctx: &Composition) -> Result<(), String> {
    if !command.positional.is_empty() {
        return Err("unexpected argument".into());
    }
    if command
        .value("output")
        .is_some_and(|v| !matches!(v, "text" | "json"))
    {
        return Err("output must be text or json".into());
    }
    let scope = command.value("scope").unwrap_or("user");
    if !matches!(scope, "user" | "project" | "all") {
        return Err("scope must be user, project, or all".into());
    }
    let working_dir = command
        .value("working-dir")
        .map_or_else(|| ctx.cwd.clone(), std::path::PathBuf::from);
    let top: usize = command
        .value("top")
        .unwrap_or("20")
        .parse()
        .map_err(|_| "invalid --top")?;
    let tools = [
        "git",
        "docker",
        "podman",
        "container",
        "bwrap",
        "sandbox-exec",
    ]
    .into_iter()
    .map(|name| {
        (
            name.to_owned(),
            serde_json::Value::Bool(find_tool(ctx, name)),
        )
    })
    .collect::<serde_json::Map<_, _>>();
    let containers = match ContainerRegistryStore::open(&ctx.app_root) {
        Ok(store) => store.list().into_iter().map(|p| serde_json::json!({"name": p.name, "runtime": format!("{:?}", p.runtime), "image": p.image, "default": p.is_default})).collect::<Vec<_>>(),
        Err(_) => Vec::new(),
    };
    // Inspect the directory entry only. No legacy data is opened or traversed.
    let legacy_meta = std::fs::symlink_metadata(ctx.home.join(".riela"));
    let legacy = legacy_meta.is_ok();
    let legacy_symlink = legacy_meta.is_ok_and(|m| m.file_type().is_symlink());
    let mut stores = Vec::new();
    let mut roots = Vec::new();
    if matches!(scope, "user" | "all") {
        roots.push(ctx.app_root.clone());
    }
    if matches!(scope, "project" | "all") {
        roots.push(working_dir.join(".noko"));
    }
    for root in roots {
        if let Ok(entries) = std::fs::read_dir(root) {
            for entry in entries.flatten() {
                let path = entry.path();
                stores.push((path.clone(), directory_size(&path)));
            }
        }
    }
    stores.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let storage_bytes: u64 = stores.iter().map(|(_, bytes)| bytes).sum();
    stores.truncate(top);
    let stores: Vec<_> = stores
        .into_iter()
        .map(|(path, bytes)| serde_json::json!({"path": path, "bytes": bytes}))
        .collect();
    let config_status = config_report(ctx);
    let package_sync = package_sync_report(ctx, &working_dir, scope);
    let report = serde_json::json!({
        "home": ctx.home, "app_root": ctx.app_root, "working_dir": working_dir,
        "config": config_status,
        "package_sync": package_sync,
        "legacy_riela_present": legacy, "legacy_riela_symlink": legacy_symlink, "tools": tools,
        "storage": { "scope": scope, "bytes": storage_bytes, "stores": stores },
        "bubblewrap_version": bubblewrap_version(ctx),
        "sandbox_backends": { "bubblewrap": find_tool(ctx, "bwrap"), "sandbox_exec": find_tool(ctx, "sandbox-exec"), "container": find_tool(ctx, "docker") || find_tool(ctx, "podman") || find_tool(ctx, "container") },
        "containers": containers,
    });
    if command.value("output") == Some("json") {
        println!("{report}");
    } else if let Some(map) = report.as_object() {
        for (key, value) in map {
            println!("{key}: {value}");
        }
    }
    Ok(())
}
/// Detected `bwrap --version` against the 0.13.1 requirement; the container
/// sandbox backend is the alternative when it is not met (D-P11-BWRAP-VERSION).
fn bubblewrap_version(ctx: &Composition) -> serde_json::Value {
    let required = noko_sandbox::BUBBLEWRAP_REQUIRED_VERSION;
    let Some(path) = find_tool_path(ctx, "bwrap") else {
        return serde_json::json!({"required": required, "detected": null, "satisfied": false});
    };
    let output = std::process::Command::new(path)
        .arg("--version")
        .env_clear()
        .stdin(std::process::Stdio::null())
        .output()
        .ok()
        .filter(|out| out.status.success());
    let detected = output
        .as_ref()
        .and_then(|out| std::str::from_utf8(&out.stdout).ok())
        .map(|text| text.trim().to_owned());
    let satisfied = output
        .as_ref()
        .is_some_and(|out| noko_sandbox::bubblewrap_version_is_supported(&out.stdout));
    let mut report = serde_json::json!({
        "required": required, "detected": detected, "satisfied": satisfied,
    });
    if !satisfied {
        report["advice"] =
            "install upstream Bubblewrap 0.13.1 or later, or use the container sandbox backend"
                .into();
    }
    report
}

fn find_tool_path(ctx: &Composition, name: &str) -> Option<std::path::PathBuf> {
    ctx.env
        .get("PATH")
        .into_iter()
        .flat_map(|path| std::env::split_paths(path))
        .filter(|path| path.is_absolute())
        .map(|dir| dir.join(name))
        .find(|path| path.is_file())
}

fn find_tool(ctx: &Composition, name: &str) -> bool {
    ctx.env
        .get("PATH")
        .into_iter()
        .flat_map(|path| std::env::split_paths(path))
        .filter(|path| path.is_absolute())
        .map(|dir| dir.join(name))
        .any(|path| path.is_file())
}

fn directory_size(path: &std::path::Path) -> u64 {
    let mut remaining = 100_000;
    directory_size_bounded(path, 0, &mut remaining)
}

fn directory_size_bounded(path: &std::path::Path, depth: usize, remaining: &mut usize) -> u64 {
    if depth > 64 || *remaining == 0 {
        return 0;
    }
    *remaining -= 1;
    let Ok(metadata) = std::fs::symlink_metadata(path) else {
        return 0;
    };
    if metadata.file_type().is_symlink() {
        return 0;
    }
    if !metadata.is_dir() {
        return metadata.len();
    }
    std::fs::read_dir(path)
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| directory_size_bounded(&entry.path(), depth + 1, remaining))
        .sum()
}

const UNSYNCED_PACKAGE_HINT: &str = "package store not synced to database; run 'noko package sync'";

fn config_report(ctx: &Composition) -> serde_json::Value {
    let path = ctx.config_location().path.display().to_string();
    match ctx.config_admission() {
        ConfigAdmission::AbsentDefaults(_) => serde_json::json!({
            "path": path,
            "valid": true,
            "state": "absent_defaults",
        }),
        ConfigAdmission::Valid(_) => serde_json::json!({
            "path": path,
            "valid": true,
            "state": "valid",
        }),
        ConfigAdmission::Invalid(err) => serde_json::json!({
            "path": path,
            "valid": false,
            "state": "invalid",
            "error": err.message,
        }),
    }
}

fn read_synced_lock_digest(
    db_path: &Path,
    scope: PackageScope,
    store_root: &str,
) -> Option<String> {
    if !db_path.is_file() {
        return None;
    }
    let db = noko_store_sqlite::schema::open_db_file_strict_read_only(db_path).ok()?;
    let scope_str = match scope {
        PackageScope::User => "user",
        PackageScope::Project => "project",
    };
    let conn = db.connection();
    let has_table: bool = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='package_sync_state')",
            [],
            |row| row.get::<_, i64>(0).map(|v| v != 0),
        )
        .ok()?;
    if !has_table {
        return None;
    }
    let mut stmt = conn
        .prepare(
            "SELECT lock_digest FROM package_sync_state WHERE store_scope = ?1 AND store_root = ?2",
        )
        .ok()?;
    let mut rows = stmt.query(params![scope_str, store_root]).ok()?;
    match rows.next().ok()? {
        Some(row) => row.get::<_, String>(0).ok(),
        None => None,
    }
}

fn package_sync_report(ctx: &Composition, working_dir: &Path, scope: &str) -> serde_json::Value {
    let db_path = ctx
        .runtime_config()
        .ok()
        .map(|cfg| cfg.paths.database.clone());
    let mut stores = Vec::new();
    let candidates = [
        ("user", PackageScope::User, ctx.home.join(".noko")),
        ("project", PackageScope::Project, working_dir.join(".noko")),
    ];
    for (name, pkg_scope, store_root) in candidates {
        if scope != "all" && scope != name {
            continue;
        }
        let packages_dir = store_root.join("packages");
        if !packages_dir.is_dir() {
            continue;
        }
        let canonical_root = std::fs::canonicalize(&store_root).unwrap_or(store_root);
        let reader = noko_pkg::installed::InstalledReader::new(
            canonical_root.join("packages"),
            lockfile_root_for(pkg_scope, &canonical_root),
        );
        let observed = reader
            .with_shared_guard_and_lock_digest(|_guard, digest| Ok(digest.map(str::to_owned)));
        match observed {
            Ok(Some(lock_digest)) => {
                let root_str = canonical_root.to_string_lossy();
                let synced_digest = db_path
                    .as_deref()
                    .and_then(|db| read_synced_lock_digest(db, pkg_scope, &root_str));
                let normalized_lock = lock_digest.strip_prefix("sha256:").unwrap_or(&lock_digest);
                let synced = synced_digest.as_deref() == Some(normalized_lock);
                let mut entry = serde_json::json!({
                    "scope": name,
                    "store_root": canonical_root,
                    "synced": synced,
                });
                if !synced {
                    entry["hint"] = UNSYNCED_PACKAGE_HINT.into();
                }
                stores.push(entry);
            }
            Ok(None) => {}
            Err(err) => {
                stores.push(serde_json::json!({
                    "scope": name,
                    "store_root": canonical_root,
                    "synced": false,
                    "hint": UNSYNCED_PACKAGE_HINT,
                    "error": err.to_string(),
                }));
            }
        }
    }
    serde_json::Value::Array(stores)
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_fsafe::{PrivateDirOptions, ensure_private_dir, write_private};

    #[test]
    fn doctor_reports_valid_config_and_unsynced_package_store_hint() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let xdg = root.join("xdg");
        let work = root.join("work");
        std::fs::create_dir_all(&work).unwrap();
        let db_path = root.join("db/noko.sqlite");
        let config_path = xdg.join("noko/config.toml");
        ensure_private_dir(config_path.parent().unwrap(), &PrivateDirOptions::default()).unwrap();
        let toml = format!(
            "[paths]\ndatabase = {}\n",
            toml::Value::String(db_path.display().to_string())
        );
        write_private(&config_path, toml.as_bytes()).unwrap();

        // Create a trusted user package store with a lockfile so it is unsynced against the empty DB.
        let store_root = root.join(".noko");
        let packages_dir = store_root.join("packages");
        ensure_private_dir(&packages_dir, &PrivateDirOptions::default()).unwrap();
        write_private(
            &store_root.join("packages.lock.json"),
            br#"{"version":1,"packages":{}}"#,
        )
        .unwrap();

        let mut env = noko_sandbox::EnvMap::new();
        env.insert("XDG_CONFIG_HOME".into(), xdg.display().to_string());
        let ctx = Composition::from_parts(
            Default::default(),
            env,
            root.clone(),
            work.clone(),
            root.join("app"),
            root.join("noko"),
        );

        let cfg = config_report(&ctx);
        assert_eq!(cfg["valid"], serde_json::Value::Bool(true));
        assert_eq!(cfg["state"], "valid");

        let sync = package_sync_report(&ctx, &work, "all");
        let arr = sync.as_array().unwrap();
        assert_eq!(arr.len(), 1);
        assert_eq!(arr[0]["scope"], "user");
        assert_eq!(arr[0]["synced"], serde_json::Value::Bool(false));
        assert_eq!(arr[0]["hint"], UNSYNCED_PACKAGE_HINT);
    }
}
