//! Structural and workspace catalog checks.
use crate::manifest::{Manifest, PluginManifestRef, Target, UnitKind};
use std::{collections::HashSet, path::Path};
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidationError(pub String);
impl std::fmt::Display for ValidationError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}
const FORBIDDEN_WORKFLOW_EXECUTABLE: &str = "noko-meta-marketing-trusted-head-broker";

fn fail(errors: &mut Vec<ValidationError>, msg: impl Into<String>) {
    errors.push(ValidationError(msg.into()));
}
fn finish(errors: Vec<ValidationError>) -> Result<(), Vec<ValidationError>> {
    if errors.is_empty() {
        Ok(())
    } else {
        Err(errors)
    }
}
pub fn validate_manifest(m: &Manifest) -> Result<(), Vec<ValidationError>> {
    let mut e = Vec::new();
    let mut units = HashSet::new();
    let mut bins = HashSet::new();
    let mut formulas = HashSet::new();
    let standalone = ["noko", "noko-app", "noko-ai-agents", "noko-apple"];
    let all_targets = [
        Target::DarwinArm64,
        Target::DarwinX64,
        Target::LinuxArm64,
        Target::LinuxX64,
    ];
    let mut casks = 0;
    for u in &m.units {
        if !units.insert(u.name.as_str()) {
            fail(&mut e, format!("duplicate unit {}", u.name));
        }
        let expected_standalone = standalone.contains(&u.name.as_str());
        if u.standalone_only != expected_standalone {
            fail(&mut e, format!("invalid standalone unit {}", u.name));
        }
        if expected_standalone && u.plugin_dir.is_some()
            || !expected_standalone
                && u.plugin_dir.as_deref()
                    != u.name
                        .strip_prefix("noko-")
                        .map(|s| format!("crates/plugins/{s}"))
                        .as_deref()
        {
            fail(&mut e, format!("invalid plugin directory {}", u.name));
        }
        if u.description.trim().is_empty()
            || u.name.to_lowercase().contains("gateway")
            || u.description.to_lowercase().contains("gateway")
        {
            fail(&mut e, format!("invalid description or name {}", u.name));
        }
        if u.version_command
            != if u.name == "noko-x" {
                "version"
            } else {
                "--version"
            }
        {
            fail(&mut e, format!("invalid version command {}", u.name));
        }
        if u.name == "noko-apple" || u.name == "noko-app" {
            if u.targets != [Target::DarwinArm64] {
                fail(&mut e, format!("invalid macOS targets {}", u.name));
            }
        } else if u.targets.len() != 4 || all_targets.iter().any(|t| !u.targets.contains(t)) {
            fail(&mut e, format!("invalid targets {}", u.name));
        }
        if u.name == "noko-apple" && !u.libexec.iter().any(|s| s == "NokoAppleNotifier.app") {
            fail(&mut e, "missing notifier");
        }
        if u.kind == UnitKind::Cask {
            casks += 1;
            if u.name != "noko-app" || u.binaries != ["noko-app"] || !u.formulas.is_empty() {
                fail(&mut e, "invalid cask");
            }
        } else if u.name == "noko-app"
            || u.formulas.len() != u.binaries.len()
            || u.binaries.iter().any(|b| !u.formulas.contains(b))
        {
            fail(&mut e, format!("formula mapping {}", u.name));
        }
        for b in &u.binaries {
            if !bins.insert(b.as_str()) || b.to_lowercase().contains("gateway") {
                fail(&mut e, format!("invalid or duplicate binary {b}"));
            }
            let lower = b.ends_with("-reader")
                || b.strip_suffix("-writer").is_some_and(|prefix| {
                    ["-admin", "-deleter", "-trusted-head-broker"]
                        .iter()
                        .any(|suffix| u.binaries.contains(&format!("{prefix}{suffix}")))
                })
                || b.ends_with("-draft")
                || b.ends_with("-threads")
                || b.ends_with("-message-box");
            if lower
                && u.binaries.len() > 1
                && !u
                    .tier_forbids
                    .get(b)
                    .is_some_and(|v| !v.is_empty() && v.iter().all(|x| !x.trim().is_empty()))
            {
                fail(&mut e, format!("missing tier rule {b}"));
            }
        }
        if u.name == "noko-pdf"
            && !u.tier_forbids.get("noko-pdf-reader").is_some_and(|rules| {
                ["noko-plugin-pdf-write", "noko-plugin-pdf-cli-full"]
                    .iter()
                    .all(|required| rules.iter().any(|rule| rule == required))
            })
        {
            fail(&mut e, "missing required PDF reader tier rules");
        }
        for f in &u.formulas {
            if !formulas.insert(f.as_str()) || f.to_lowercase().contains("gateway") {
                fail(&mut e, format!("invalid or duplicate formula {f}"));
            }
        }
    }
    if units.len() != 25 || bins.len() != 61 || formulas.len() != 60 || casks != 1 {
        fail(&mut e, "incorrect catalog counts");
    }
    finish(e)
}
pub fn validate_workspace_catalog(
    m: &Manifest,
    bins_root: &Path,
    plugins_root: &Path,
) -> Result<(), Vec<ValidationError>> {
    let mut e = validate_manifest(m).err().unwrap_or_default();
    let bins: HashSet<_> = m
        .units
        .iter()
        .flat_map(|u| u.binaries.iter().map(String::as_str))
        .collect();
    match std::fs::read_dir(bins_root) {
        Ok(entries) => {
            for entry in entries {
                match entry {
                    Ok(entry) => match entry.file_type() {
                        Ok(t) if t.is_dir() => {
                            let name = entry.file_name().to_string_lossy().into_owned();
                            if !bins.contains(name.as_str()) {
                                fail(&mut e, format!("unmapped binary {name}"));
                            }
                        }
                        Ok(_) => {}
                        Err(err) => fail(&mut e, err.to_string()),
                    },
                    Err(err) => fail(&mut e, err.to_string()),
                }
            }
        }
        Err(err) => fail(&mut e, err.to_string()),
    }
    for b in &bins {
        if !bins_root.join(b).is_dir() {
            fail(&mut e, format!("missing binary {b}"));
        }
    }
    if plugins_root.join("apple/noko-plugin.toml").exists() {
        fail(&mut e, "Apple workflow binding forbidden");
    }
    let mut ids = HashSet::new();
    for u in m.units.iter().filter(|u| !u.standalone_only) {
        let Some(dir) = u
            .plugin_dir
            .as_deref()
            .and_then(|s| s.strip_prefix("crates/plugins/"))
        else {
            continue;
        };
        let path = plugins_root.join(dir).join("noko-plugin.toml");
        let parsed = std::fs::read_to_string(&path)
            .map_err(|x| x.to_string())
            .and_then(|s| toml::from_str::<PluginManifestRef>(&s).map_err(|x| x.to_string()));
        match parsed {
            Ok(p) => {
                if p.id.trim().is_empty() || p.id.to_lowercase().contains("apple") {
                    fail(&mut e, format!("invalid plugin id {}", p.id));
                }
                for r in p.actions.iter().chain(&p.events).chain(&p.startup) {
                    if r.executable == FORBIDDEN_WORKFLOW_EXECUTABLE {
                        fail(
                            &mut e,
                            format!(
                                "forbidden workflow executable {} in plugin {}",
                                r.executable, p.id
                            ),
                        );
                    }
                    if !bins.contains(r.executable.as_str())
                        || !bins_root.join(&r.executable).is_dir()
                    {
                        fail(&mut e, format!("dangling executable {}", r.executable));
                    }
                    for id in &r.workflow_ids {
                        if !ids.insert(id.clone()) {
                            fail(&mut e, format!("duplicate workflow id {id}"));
                        }
                    }
                }
            }
            Err(err) => fail(&mut e, format!("{}: {err}", path.display())),
        }
    }
    finish(e)
}

/// Validate the part of the catalog already present in an incremental workspace.
pub fn validate_present_workspace_catalog(
    m: &Manifest,
    bins_root: &Path,
    plugins_root: &Path,
) -> Result<(), Vec<ValidationError>> {
    let mut errors = validate_manifest(m).err().unwrap_or_default();
    let bins: HashSet<_> = m
        .units
        .iter()
        .flat_map(|u| u.binaries.iter().map(String::as_str))
        .collect();
    if bins_root.exists() {
        match std::fs::read_dir(bins_root) {
            Ok(entries) => {
                for entry in entries {
                    match entry {
                        Ok(entry) => match entry.file_type() {
                            Ok(t) if t.is_dir() => {
                                let name = entry.file_name().to_string_lossy().into_owned();
                                if !bins.contains(name.as_str()) {
                                    fail(&mut errors, format!("unmapped binary {name}"));
                                }
                            }
                            Ok(_) => {}
                            Err(err) => fail(&mut errors, err.to_string()),
                        },
                        Err(err) => fail(&mut errors, err.to_string()),
                    }
                }
            }
            Err(err) => fail(&mut errors, err.to_string()),
        }
    }
    if plugins_root.join("apple/noko-plugin.toml").exists() {
        fail(&mut errors, "Apple workflow binding forbidden");
    }
    let mut ids = HashSet::new();
    if plugins_root.exists() {
        match std::fs::read_dir(plugins_root) {
            Ok(entries) => {
                for entry in entries {
                    let entry = match entry {
                        Ok(entry) => entry,
                        Err(err) => {
                            fail(&mut errors, err.to_string());
                            continue;
                        }
                    };
                    match entry.file_type() {
                        Ok(t) if t.is_dir() => {}
                        Ok(_) => continue,
                        Err(err) => {
                            fail(&mut errors, err.to_string());
                            continue;
                        }
                    }
                    let name = entry.file_name().to_string_lossy().into_owned();
                    if name == "apple" {
                        continue;
                    }
                    let expected = format!("crates/plugins/{name}");
                    if !m
                        .units
                        .iter()
                        .any(|u| !u.standalone_only && u.plugin_dir.as_deref() == Some(&expected))
                    {
                        fail(&mut errors, format!("unmapped plugin {name}"));
                    }
                    let path = entry.path().join("noko-plugin.toml");
                    match read_plugin(&path) {
                        Ok(p) => {
                            if p.id.trim().is_empty() || p.id.to_lowercase().contains("apple") {
                                fail(&mut errors, format!("invalid plugin id {}", p.id));
                            }
                            if p.description
                                .as_ref()
                                .is_some_and(|d| d.to_lowercase().contains("gateway"))
                            {
                                fail(&mut errors, format!("invalid plugin description {name}"));
                            }
                            for r in p.actions.iter().chain(&p.events).chain(&p.startup) {
                                if r.executable == FORBIDDEN_WORKFLOW_EXECUTABLE {
                                    fail(
                                        &mut errors,
                                        format!(
                                            "forbidden workflow executable {} in plugin {}",
                                            r.executable, p.id
                                        ),
                                    );
                                }
                                if !bins.contains(r.executable.as_str())
                                    || (bins_root.exists()
                                        && !bins_root.join(&r.executable).is_dir())
                                {
                                    fail(
                                        &mut errors,
                                        format!("dangling executable {}", r.executable),
                                    );
                                }
                                for id in &r.workflow_ids {
                                    if !ids.insert(id.clone()) {
                                        fail(&mut errors, format!("duplicate workflow id {id}"));
                                    }
                                }
                            }
                        }
                        Err(err) => fail(&mut errors, format!("{}: {err}", path.display())),
                    }
                }
            }
            Err(err) => fail(&mut errors, err.to_string()),
        }
    }
    if let Err(mut binding_errors) = validate_w3_amend_01_bindings(plugins_root) {
        errors.append(&mut binding_errors);
    }
    finish(errors)
}

fn read_plugin(path: &Path) -> Result<PluginManifestRef, String> {
    std::fs::read_to_string(path)
        .map_err(|e| e.to_string())
        .and_then(|s| toml::from_str(&s).map_err(|e| e.to_string()))
}

/// Enforce compile-time tier bindings for the OCR and YouTube plugin actions.
pub fn validate_w3_amend_01_bindings(plugins_root: &Path) -> Result<(), Vec<ValidationError>> {
    let mut errors = Vec::new();
    let ocr = [
        (
            "read",
            "noko/google-document-ocr-read",
            "noko-google-document-ocr-reader",
        ),
        (
            "write",
            "noko/google-document-ocr-write",
            "noko-google-document-ocr-writer",
        ),
        (
            "delete",
            "noko/google-document-ocr-delete",
            "noko-google-document-ocr-deleter",
        ),
    ];
    let youtube = [
        ("read", "noko/youtube-read", "noko-youtube-reader"),
        ("read", "riela/youtube-gateway-read", "noko-youtube-reader"),
        ("collect", "noko/youtube-collect", "noko-youtube-reader"),
        ("collect", "riela/youtube-collect", "noko-youtube-reader"),
        ("write", "noko/youtube-write", "noko-youtube"),
    ];
    for (dir, required) in [
        ("google-document-ocr", ocr.as_slice()),
        ("youtube", youtube.as_slice()),
    ] {
        let path = plugins_root.join(dir).join("noko-plugin.toml");
        if !path.exists() {
            continue;
        }
        match read_plugin(&path) {
            Ok(p) => {
                for &(name, id, executable) in required {
                    if !p.actions.iter().any(|a| {
                        a.name == name
                            && a.executable == executable
                            && a.workflow_ids.iter().any(|w| w == id)
                    }) {
                        fail(
                            &mut errors,
                            format!("invalid action binding {dir}: {name} {id}"),
                        );
                    }
                }
                for action in &p.actions {
                    let forbidden = if dir == "google-document-ocr" {
                        action.executable == "noko-google-document-ocr"
                    } else {
                        action.name != "write" && action.executable != "noko-youtube-reader"
                    };
                    if forbidden {
                        fail(
                            &mut errors,
                            format!("invalid action executable {dir}: {}", action.name),
                        );
                    }
                }
            }
            Err(err) => fail(&mut errors, format!("{}: {err}", path.display())),
        }
    }
    finish(errors)
}
