//! Read-only environment diagnostics.
use super::{Command, Composition};
use noko_sandbox::ContainerRegistryStore;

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
    let report = serde_json::json!({
        "home": ctx.home, "app_root": ctx.app_root, "working_dir": working_dir,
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
