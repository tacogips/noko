//! Source verification and external representation. Fail closed if an inventory is unavailable.
use crate::{AuditSnapshot, DefectRow, DriftRow, GapRow, TraceRow, cutover_ready};
use serde::{Deserialize, Serialize};
use std::{
    fmt, fs,
    path::{Path, PathBuf},
    process::Command,
};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct TreePin {
    pub path: PathBuf,
    pub revision: String,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct PinnedTrees {
    pub riela: TreePin,
    pub vemna: TreePin,
    pub noko: PathBuf,
    pub companions: Vec<TreePin>,
}
impl PinnedTrees {
    /// Resolve portable upstream paths against an explicitly supplied absolute root.
    pub fn resolve_tree_roots(&mut self, root: Option<&Path>) -> Result<(), AuditError> {
        for pin in std::iter::once(&mut self.riela)
            .chain(std::iter::once(&mut self.vemna))
            .chain(self.companions.iter_mut())
        {
            if let Ok(relative) = pin.path.strip_prefix("<VEMNA_ROOT>") {
                let root = root.filter(|p| p.is_absolute()).ok_or_else(|| {
                    AuditError(
                        "--vemna-root must be an absolute path when trees.json uses <VEMNA_ROOT>"
                            .into(),
                    )
                })?;
                pin.path = root.join(relative);
            }
        }
        Ok(())
    }
}
#[derive(Clone, Debug, Default)]
pub struct Ledgers {
    pub rows: Vec<TraceRow>,
    pub defects: Vec<DefectRow>,
    pub gaps: Vec<GapRow>,
    pub drifts: Vec<DriftRow>,
}
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct GateEvidence {
    pub formal_clean: bool,
    pub archtest_clean: bool,
    pub supply_chain_clean: bool,
}
#[derive(Clone, Debug, Serialize)]
pub struct AuditReport {
    pub ready: bool,
    pub missing_ids: Vec<String>,
    pub missing_defect_ids: Vec<String>,
    pub duplicate_row_ids: Vec<String>,
    pub invalid_row_ids: Vec<String>,
    pub duplicate_defect_ids: Vec<String>,
    pub invalid_defect_ids: Vec<String>,
    pub open_blocker_ids: Vec<String>,
    pub pending_drift_trees: Vec<String>,
    pub failed_gates: Vec<String>,
    pub unverified_target_ids: Vec<String>,
    pub unverified_plan_ids: Vec<String>,
    pub unverified_test_ids: Vec<String>,
    pub invalid_waiver_ids: Vec<String>,
}
#[derive(Debug)]
pub struct AuditError(pub String);
impl fmt::Display for AuditError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}
impl std::error::Error for AuditError {}
fn verify_pins(trees: &PinnedTrees) -> Result<(), AuditError> {
    const RIELA: &str = "53f3a229bb03d7950df28ec8749c1f98c2635b47";
    const VEMNA: &str = "515c89c129a340a0c0ff8cebf3b03c4577e4d6e8";
    const COMPANIONS: [&str; 6] = [
        "296069e841634cd4bb9bc4515602d836e49231ec",
        "e791368e406d05ca34dca5fae355aa68ca0c4b3f",
        "b8479b118302154bafc8249c566d6c6ab8536769",
        "8caf4144bb6aef931b2fcaf91f28c8794c3d7f6d",
        "3cacc5f7e5147d95705bb4523c10a6b348f69b25",
        "ead787c7e68965a48a0706f221719354ceb8745b",
    ];
    if trees.riela.revision != RIELA
        || trees.vemna.revision != VEMNA
        || trees.companions.len() != COMPANIONS.len()
        || !COMPANIONS.iter().all(|revision| {
            trees
                .companions
                .iter()
                .filter(|tree| tree.revision == *revision)
                .count()
                == 1
        })
    {
        return Err(AuditError("required source pins missing or changed".into()));
    }
    Ok(())
}
fn resolve_git(path: &std::ffi::OsStr) -> Result<PathBuf, AuditError> {
    std::env::split_paths(path)
        .filter(|dir| dir.is_absolute())
        .map(|dir| dir.join("git"))
        .find_map(|candidate| {
            let metadata = fs::metadata(&candidate).ok()?;
            if !metadata.is_file() {
                return None;
            }
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                if metadata.permissions().mode() & 0o111 == 0 {
                    return None;
                }
            }
            fs::canonicalize(candidate).ok()
        })
        .ok_or_else(|| AuditError("git executable not found in PATH".into()))
}

fn verify_tree_with_git(tree: &TreePin, git: &Path) -> Result<(), AuditError> {
    let output = Command::new(git)
        .env_clear()
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .arg("-C")
        .arg(&tree.path)
        .args(["rev-parse", "HEAD"])
        .output()
        .map_err(|e| AuditError(format!("{}: {e}", tree.path.display())))?;
    if !output.status.success() {
        return Err(AuditError(format!(
            "cannot inspect {}",
            tree.path.display()
        )));
    }
    let actual = std::str::from_utf8(&output.stdout)
        .map_err(|e| AuditError(e.to_string()))?
        .trim();
    if tree.revision.len() < 8 || !actual.starts_with(&tree.revision) {
        return Err(AuditError(format!(
            "tree drift at {}: expected {}, got {actual}",
            tree.path.display(),
            tree.revision
        )));
    }
    let status = Command::new(git)
        .env_clear()
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .arg("-C")
        .arg(&tree.path)
        .args(["status", "--porcelain", "--untracked-files=no"])
        .output()
        .map_err(|e| AuditError(e.to_string()))?;
    if !status.status.success() || !status.stdout.is_empty() {
        return Err(AuditError(format!(
            "tree dirty or inaccessible: {}",
            tree.path.display()
        )));
    }
    Ok(())
}
fn read(path: &Path) -> Result<String, AuditError> {
    fs::read_to_string(path).map_err(|e| AuditError(format!("{}: {e}", path.display())))
}
fn section(text: &str, n: usize) -> Result<&str, AuditError> {
    let start = format!("## {n}.");
    let mut lines = text.split_inclusive('\n');
    let mut offset = 0;
    let mut begin = None;
    for line in lines.by_ref() {
        if line.starts_with(&start) {
            begin = Some(offset + line.len());
            break;
        }
        offset += line.len();
    }
    let begin = begin.ok_or_else(|| AuditError(format!("missing section {n}")))?;
    let tail = &text[begin..];
    let end = tail.find("\n## ").unwrap_or(tail.len());
    Ok(&tail[..end])
}
// Exact legacy leaf IDs remain required in the ledger, even where D25, D12,
// D14, or the owner exclusions remove the old CLI surface. Workflow run is
// retained as an undocumented upstream leaf, pending its ledger disposition.
const LEGACY_CLI_EXCLUSIONS: &[&str] = &[
    "cli:graphql note-document",
    "cli:workflow run",
    "cli:remote add",
    "cli:remote list",
    "cli:remote show",
    "cli:remote remove",
    "cli:remote use",
    "cli:ask",
    "cli:ask list",
    "cli:ask show",
    "cli:ask cancel",
    "cli:ask confirm",
    "cli:ask dismiss",
    "cli:ask remove",
    "cli:ask tool-server",
    "cli:serve pairing mint",
    "cli:serve pairing list",
    "cli:serve pairing revoke",
    "cli:bot create",
    "cli:bot list",
    "cli:bot show",
    "cli:bot update",
    "cli:bot pause",
    "cli:bot resume",
    "cli:bot remove",
    "cli:bot pin",
    "cli:bot unpin",
    "cli:bot move",
    "cli:bot snooze",
    "cli:bot unsnooze",
    "cli:bot settle",
    "cli:bot unsettle",
    "cli:bot activity",
    "cli:bot answer",
    "cli:bot memory show",
    "cli:bot memory export",
    "cli:bot memory edit",
    "cli:bot memory history",
    "cli:bot memory diff",
    "cli:bot memory undo",
    "cli:bot feedback",
    "cli:bot job run",
    "cli:bot job list",
    "cli:bot suggestion list",
    "cli:bot suggestion accept",
    "cli:bot suggestion dismiss",
    "cli:worker",
    "cli:worker status",
    "cli:kaiba instance list",
    "cli:kaiba instance show",
    "cli:kaiba instance add",
    "cli:kaiba instance update",
    "cli:kaiba instance remove",
    "cli:kaiba instance test",
    "cli:kaiba instance set-default",
    "cli:gateway list",
    "cli:gateway gmail",
    "cli:gateway x",
    "cli:gateway apple",
    "cli:gateway wrike",
    "cli:gateway notion",
    "cli:gateway google-service",
    "cli:gateway google-analytics",
    "cli:gateway google-docs",
    "cli:gateway google-sheets",
    "cli:gateway google-drive",
];
/// Extract the inventory from all pinned and documented sources.
/// `path` is the caller-provided executable search path used to resolve Git.
pub fn extract_required_ids(
    trees: &PinnedTrees,
    path: &std::ffi::OsStr,
) -> Result<Vec<String>, AuditError> {
    verify_pins(trees)?;
    let git = resolve_git(path)?;
    verify_tree_with_git(&trees.riela, &git)?;
    verify_tree_with_git(&trees.vemna, &git)?;
    for companion in &trees.companions {
        verify_tree_with_git(companion, &git)?;
    }
    let package = read(&trees.riela.path.join("Package.swift"))?;
    let targets = crate::inventory::package_targets(&package)?;
    let voice = read(&trees.riela.path.join("Sources/RielaCLI/VoiceCommand.swift"))?;
    let voice = crate::inventory::voice_commands(&voice)?;
    let families = read(
        &trees
            .riela
            .path
            .join("Sources/RielaCLI/RielaClientFamilyArguments.swift"),
    )?;
    let actions = crate::cli::direct_family_actions(&families)?;
    let nested_actions = crate::cli::nested_family_actions(&families)?;
    let other_actions =
        crate::cli::other_family_actions(&trees.riela.path.join("Sources/RielaCLI"), &families)?;
    let router = read(
        &trees
            .riela
            .path
            .join("Sources/RielaCLI/RielaClientCommandRouter.swift"),
    )?;
    let enumerator = read(
        &trees
            .riela
            .path
            .join("Sources/RielaCLI/CLISurfaceEnumeration.swift"),
    )?;
    let routes = crate::cli::reconcile_router(&router, &enumerator)?;
    let ask_tool = read(
        &trees
            .riela
            .path
            .join("Sources/RielaCLI/Ask/ToolServer/AskToolServer.swift"),
    )?;
    let manual = crate::cli::manual_actions(&families, &enumerator, &ask_tool)?;
    let cache = read(
        &trees
            .riela
            .path
            .join("Sources/RielaCLI/CacheCommands.swift"),
    )?;
    let gateway = read(
        &trees
            .riela
            .path
            .join("Sources/RielaCLI/GatewayCommand.swift"),
    )?;
    let cache_gateway = crate::cli::cache_gateway_actions(&cache, &gateway)?;
    if !routes.iter().any(|route| route == "voice") {
        return Err(AuditError("voice route missing".into()));
    }
    let commands = read(&trees.noko.join("design-docs/specs/command.md"))?;
    let units = crate::cli::documented_units(section(&commands, 5)?)?;
    let commands = section(&commands, 4)?;
    let mut documented = crate::cli::documented_commands(commands)?;
    if !read(&trees.noko.join("design-docs/specs/command.md"))?.contains("`noko version`") {
        return Err(AuditError("missing documented version command".into()));
    }
    documented.push("cli:version".into());
    for expected in ["voice listen", "voice devices"] {
        let line = commands
            .lines()
            .find(|line| line.starts_with('|') && line.contains(&format!("`{expected}`")))
            .ok_or_else(|| AuditError(format!("missing CLI command: {expected}")))?;
        let cell = line
            .split('`')
            .nth(1)
            .ok_or_else(|| AuditError("malformed CLI command".into()))?;
        let _parsed = crate::cli::command_cell(&format!("`{cell}`"))?;
    }
    let routes = read(&trees.riela.path.join("web/src/routes.ts"))?;
    let views = crate::routes::desktop_views(&routes)?;
    let api = read(
        &trees
            .riela
            .path
            .join("Sources/RielaAppSupport/RielaWebAPIRouteTable.swift"),
    )?;
    let api = crate::routes::api_routes(&api)?;
    let host = read(
        &trees
            .vemna
            .path
            .join("impl-plans/active/p8-app-host-web.md"),
    )?;
    let host = crate::routes::host_capabilities(&host)?;
    let desktop = read(&trees.riela.path.join("web/src/views/DesktopConnection.tsx"))?;
    let login = read(&trees.riela.path.join("web/src/views/ServerLoginView.tsx"))?;
    let remote = read(&trees.riela.path.join("web/src/bots/RemoteSwitcher.tsx"))?;
    let connections = crate::connections::connection_capabilities(&desktop, &login, &remote)?;
    let partial = crate::inventory::partial_vemna_inventory(&trees.vemna.path)?;
    let mut upstream = Vec::new();
    for inventory in [
        voice,
        actions,
        nested_actions,
        other_actions,
        manual,
        cache_gateway,
    ] {
        upstream.extend(inventory);
    }
    let excluded = LEGACY_CLI_EXCLUSIONS
        .iter()
        .map(|id| (*id).to_owned())
        .collect::<Vec<_>>();
    let missing = crate::surface_missing(
        &upstream,
        &documented,
        &|id| match id {
            "cli:workflow package" => "cli:package list".to_owned(),
            "cli:workflow version" => "cli:workflow version show".to_owned(),
            "cli:package registry" => "cli:package registry list".to_owned(),
            "cli:loop baseline" => "cli:loop baseline show".to_owned(),
            _ => id.to_owned(),
        },
        &excluded,
    );
    if !missing.is_empty() {
        return Err(AuditError(format!(
            "unmapped upstream CLI commands: {missing:?}"
        )));
    }
    let mut ids = Vec::new();
    for inventory in [
        targets,
        upstream,
        units,
        documented,
        views,
        api,
        host,
        connections,
        partial,
    ] {
        ids.extend(inventory);
    }
    ids.sort();
    ids.dedup();
    Ok(ids)
}
fn has_unique_ledger_row(text: &str, id: &str) -> bool {
    text.lines()
        .filter_map(|line| {
            let cell = line
                .trim_start()
                .strip_prefix('|')?
                .split('|')
                .next()?
                .trim();
            Some(cell.trim_matches(|c| c == '`' || c == '*').trim())
        })
        .filter(|cell| *cell == id)
        .count()
        == 1
}
/// Extract and validate each independently authored defect ledger.
/// `path` is the caller-provided executable search path used to resolve Git.
pub fn extract_required_defect_ids(
    trees: &PinnedTrees,
    path: &std::ffi::OsStr,
) -> Result<Vec<String>, AuditError> {
    verify_pins(trees)?;
    let git = resolve_git(path)?;
    verify_tree_with_git(&trees.vemna, &git)?;
    let qa = read(
        &trees
            .vemna
            .path
            .join("design-docs/user-qa/qa-upstream-findings.md"),
    )?;
    let mut ids = Vec::new();
    for (prefix, count) in [("F", 11), ("P", 17)] {
        for n in 1..=count {
            let id = format!("{prefix}{n}");
            if !has_unique_ledger_row(&qa, &id) {
                return Err(AuditError(format!("missing upstream defect {id}")));
            }
            ids.push(id);
        }
    }
    let wave2 = read(&trees.noko.join("design-docs/specs/design-aiagents-acp.md"))?;
    let wave2 = section(&wave2, 6)?;
    for (i, label) in [
        "Environment variable defaults",
        "--permissions",
        "ACP unbounded line buffer",
        "ACP unaddressed error responses",
        "GraphQL validator bugs",
        "Google OAuth client endpoints",
        "OAuth loopback",
        "Codex isolated",
        "Codex `auth.json`",
        "HTTP turn",
    ]
    .iter()
    .enumerate()
    {
        if wave2
            .lines()
            .filter(|line| {
                let mut cells = line.strip_prefix('|').unwrap_or("").split('|');
                let first = cells.next().unwrap_or("").trim();
                first.contains(label)
                    && line
                        .rsplit('|')
                        .nth(1)
                        .is_some_and(|cell| cell.contains("D21"))
            })
            .count()
            != 1
        {
            return Err(AuditError(format!("missing Wave 2 source row {label}")));
        }
        ids.push(format!("W2-D21-{:02}", i + 1));
    }
    for (file, sec, prefix, count) in [
        ("design-plugins-google-productivity.md", 5, "D21-", 12),
        ("design-plugins-social-web-apple.md", 8, "W4-D21-", 12),
        ("design-workflow-runner.md", 12, "U-P4-", 10),
        ("design-work-pkg-registry.md", 9, "D21-W6-", 10),
        ("design-server-cli-bots-ask.md", 11, "U-P6-", 11),
        ("design-server-cli-bots-ask.md", 11, "U-P7-", 13),
        ("design-gpui-desktop.md", 8, "U-P8-", 4),
    ] {
        let content = read(&trees.noko.join("design-docs/specs").join(file))?;
        let text = section(&content, sec)?;
        for n in 1..=count {
            let id = format!("{prefix}{n:02}");
            if !has_unique_ledger_row(text, &id) {
                return Err(AuditError(format!("missing source defect {id} in {file}")));
            }
            ids.push(id);
        }
    }
    Ok(ids)
}
/// Audit pinned sources using the caller-provided executable search path.
pub fn audit(
    trees: &PinnedTrees,
    ledgers: &Ledgers,
    gates: &GateEvidence,
    path: &std::ffi::OsStr,
) -> Result<AuditReport, AuditError> {
    let required_ids = extract_required_ids(trees, path)?;
    let required_defect_ids = extract_required_defect_ids(trees, path)?;
    Ok(report(AuditSnapshot {
        required_ids,
        required_defect_ids,
        rows: ledgers.rows.clone(),
        defects: ledgers.defects.clone(),
        gaps: ledgers.gaps.clone(),
        drifts: ledgers.drifts.clone(),
        formal_clean: gates.formal_clean,
        archtest_clean: gates.archtest_clean,
        supply_chain_clean: gates.supply_chain_clean,
    }))
}

/// Audit pinned sources and verify file-backed ledger evidence.
pub fn audit_with_evidence(
    trees: &PinnedTrees,
    ledgers: &Ledgers,
    gates: &GateEvidence,
    path: &std::ffi::OsStr,
    evidence: &crate::EvidenceInputs,
) -> Result<AuditReport, AuditError> {
    let mut report = audit(trees, ledgers, gates, path)?;
    let findings = crate::evidence::verify(&trees.noko, ledgers, evidence)?;
    report.unverified_target_ids = findings.targets;
    report.unverified_plan_ids = findings.plans;
    report.unverified_test_ids = findings.tests;
    report.invalid_waiver_ids = findings.waivers;
    report.ready &= report.unverified_target_ids.is_empty()
        && report.unverified_plan_ids.is_empty()
        && report.unverified_test_ids.is_empty()
        && report.invalid_waiver_ids.is_empty();
    Ok(report)
}

fn report(snapshot: AuditSnapshot) -> AuditReport {
    fn sorted_unique(mut ids: Vec<String>) -> Vec<String> {
        ids.sort();
        ids.dedup();
        ids
    }
    let missing_ids = snapshot
        .required_ids
        .iter()
        .filter(|id| !crate::exactly_one_valid_row(&snapshot.rows, id))
        .cloned()
        .collect();
    let missing_defect_ids = snapshot
        .required_defect_ids
        .iter()
        .filter(|id| !crate::exactly_one_valid_defect_row(&snapshot.defects, id))
        .cloned()
        .collect();
    let duplicate_row_ids = sorted_unique(
        snapshot
            .rows
            .iter()
            .filter(|row| crate::count_rows_for(&snapshot.rows, &row.id) > 1)
            .map(|row| row.id.clone())
            .collect(),
    );
    let invalid_row_ids = sorted_unique(
        snapshot
            .rows
            .iter()
            .filter(|row| !crate::valid_trace_row(row))
            .map(|row| row.id.clone())
            .collect(),
    );
    let duplicate_defect_ids = sorted_unique(
        snapshot
            .defects
            .iter()
            .filter(|row| crate::count_defects_for(&snapshot.defects, &row.id) > 1)
            .map(|row| row.id.clone())
            .collect(),
    );
    let invalid_defect_ids = sorted_unique(
        snapshot
            .defects
            .iter()
            .filter(|row| !crate::valid_defect_row(row))
            .map(|row| row.id.clone())
            .collect(),
    );
    let open_blocker_ids = sorted_unique(
        snapshot
            .gaps
            .iter()
            .filter(|row| {
                row.severity == crate::GapSeverity::Blocker && row.status == crate::GapStatus::Open
            })
            .map(|row| row.id.clone())
            .collect(),
    );
    let pending_drift_trees = sorted_unique(
        snapshot
            .drifts
            .iter()
            .filter(|row| row.status == crate::DriftStatus::Pending)
            .map(|row| row.tree.clone())
            .collect(),
    );
    let failed_gates = [
        ("formal", snapshot.formal_clean),
        ("archtest", snapshot.archtest_clean),
        ("supply_chain", snapshot.supply_chain_clean),
    ]
    .into_iter()
    .filter(|(_, clean)| !clean)
    .map(|(name, _)| name.to_owned())
    .collect();
    AuditReport {
        ready: cutover_ready(&snapshot),
        missing_ids,
        missing_defect_ids,
        duplicate_row_ids,
        invalid_row_ids,
        duplicate_defect_ids,
        invalid_defect_ids,
        open_blocker_ids,
        pending_drift_trees,
        failed_gates,
        unverified_target_ids: Vec::new(),
        unverified_plan_ids: Vec::new(),
        unverified_test_ids: Vec::new(),
        invalid_waiver_ids: Vec::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(unix)]
    #[test]
    fn resolve_git_requires_absolute_executable_and_canonicalizes() {
        use std::os::unix::fs::{PermissionsExt, symlink};
        let temp = tempfile::tempdir().unwrap();
        let bin = temp.path().join("bin");
        fs::create_dir(&bin).unwrap();
        let target = temp.path().join("executable");
        fs::write(&target, "#!/bin/sh\nexit 0\n").unwrap();
        fs::set_permissions(&target, fs::Permissions::from_mode(0o755)).unwrap();
        symlink(&target, bin.join("git")).unwrap();
        assert_eq!(
            resolve_git(bin.as_os_str()).unwrap(),
            target.canonicalize().unwrap()
        );
        fs::set_permissions(&target, fs::Permissions::from_mode(0o644)).unwrap();
        assert!(resolve_git(bin.as_os_str()).is_err());
        assert!(resolve_git(std::ffi::OsStr::new("relative")).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn verify_tree_clears_environment_for_both_git_commands() {
        use std::os::unix::fs::PermissionsExt;
        let temp = tempfile::tempdir().unwrap();
        let git = temp.path().join("git");
        fs::write(&git, "#!/bin/sh\n[ \"$GIT_CONFIG_NOSYSTEM\" = 1 ] || exit 1\n[ \"$GIT_CONFIG_GLOBAL\" = /dev/null ] || exit 1\n[ -z \"$HOME\" ] || exit 1\ncase \"$3\" in rev-parse) printf '%s\\n' abcdef1234567890;; status) :;; *) exit 1;; esac\n").unwrap();
        fs::set_permissions(&git, fs::Permissions::from_mode(0o755)).unwrap();
        let pin = TreePin {
            path: temp.path().to_path_buf(),
            revision: "abcdef12".into(),
        };
        assert!(verify_tree_with_git(&pin, &git).is_ok());
    }

    fn test_git() -> PathBuf {
        let output = Command::new("which").arg("git").output().unwrap();
        assert!(output.status.success());
        fs::canonicalize(String::from_utf8(output.stdout).unwrap().trim()).unwrap()
    }

    #[test]
    fn verify_tree_rejects_revision_drift_and_dirty_tracked_files() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path();
        let git_path = test_git();
        let git = |args: &[&str]| {
            let output = Command::new(&git_path)
                .arg("-C")
                .arg(path)
                .args(args)
                .env_clear()
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .env("GIT_CONFIG_GLOBAL", "/dev/null")
                .env("GIT_AUTHOR_NAME", "Fixture")
                .env("GIT_AUTHOR_EMAIL", "fixture@example.invalid")
                .env("GIT_COMMITTER_NAME", "Fixture")
                .env("GIT_COMMITTER_EMAIL", "fixture@example.invalid")
                .output()
                .unwrap();
            assert!(output.status.success(), "git failed: {:?}", args);
            String::from_utf8(output.stdout).unwrap()
        };
        git(&["init", "-q"]);
        fs::write(path.join("tracked"), "original").unwrap();
        git(&["add", "tracked"]);
        git(&["commit", "-qm", "fixture"]);
        let revision = git(&["rev-parse", "HEAD"]).trim().to_owned();
        let pin = TreePin {
            path: path.to_path_buf(),
            revision,
        };
        assert!(verify_tree_with_git(&pin, &git_path).is_ok());
        let drift = TreePin {
            revision: "00000000".into(),
            ..pin.clone()
        };
        assert!(
            verify_tree_with_git(&drift, &git_path)
                .unwrap_err()
                .0
                .contains("tree drift")
        );
        fs::write(path.join("tracked"), "changed").unwrap();
        assert!(
            verify_tree_with_git(&pin, &git_path)
                .unwrap_err()
                .0
                .contains("tree dirty")
        );
    }

    #[test]
    fn report_names_extra_invalid_and_duplicate_rows_and_all_blockers() {
        let row = TraceRow {
            id: "extra".into(),
            origin: crate::SourceOrigin::Riela,
            category: crate::AuditCategory::Subsystem,
            disposition: crate::Disposition::Ported,
            exclusion_reason: None,
            rust_targets: vec![],
            plan_ref: None,
            test_evidence: vec![],
            lean_spec: None,
        };
        let defect = DefectRow {
            id: "bad-defect".into(),
            upstream_ref: String::new(),
            status: crate::DefectStatus::Remediated,
            remediation_ref: String::new(),
            verifier_ref: String::new(),
        };
        let snapshot = AuditSnapshot {
            required_ids: vec![],
            required_defect_ids: vec![],
            rows: vec![row.clone(), row],
            defects: vec![defect.clone(), defect],
            gaps: vec![GapRow {
                id: "gap".into(),
                severity: crate::GapSeverity::Blocker,
                status: crate::GapStatus::Open,
            }],
            drifts: vec![DriftRow {
                tree: "tree".into(),
                status: crate::DriftStatus::Pending,
            }],
            formal_clean: false,
            archtest_clean: false,
            supply_chain_clean: false,
        };
        let result = report(snapshot);
        assert!(!result.ready);
        assert_eq!(result.duplicate_row_ids, ["extra"]);
        assert_eq!(result.invalid_row_ids, ["extra"]);
        assert_eq!(result.duplicate_defect_ids, ["bad-defect"]);
        assert_eq!(result.invalid_defect_ids, ["bad-defect"]);
        assert_eq!(result.open_blocker_ids, ["gap"]);
        assert_eq!(result.pending_drift_trees, ["tree"]);
        assert_eq!(result.failed_gates, ["formal", "archtest", "supply_chain"]);
    }
    #[test]
    fn source_ledger_accepts_bold_and_backtick_ids_but_rejects_omission_and_duplicates() {
        let rows = "| **W4-D21-01** | item |\n| `D21-01` | item |\n";
        assert!(has_unique_ledger_row(rows, "W4-D21-01"));
        assert!(has_unique_ledger_row(rows, "D21-01"));
        assert!(!has_unique_ledger_row(rows, "W4-D21-02"));
        assert!(!has_unique_ledger_row(&format!("{rows}{rows}"), "D21-01"));
    }
    #[test]
    fn pinned_sources_yield_all_defect_families() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
        let json = fs::read_to_string(root.join("testdata/audit/trees.json")).expect("tree pins");
        let mut trees: PinnedTrees = serde_json::from_str(&json).expect("valid tree pins");
        trees
            .resolve_tree_roots(Some(
                &root.join("../vemna").canonicalize().expect("upstream root"),
            ))
            .expect("resolve pins");
        trees.noko = root;
        let git = test_git();
        let ids = extract_required_defect_ids(&trees, git.parent().unwrap().as_os_str())
            .expect("authoritative defect sources");
        assert_eq!(ids.len(), 110);
        for id in [
            "F1",
            "F11",
            "P2",
            "P17",
            "W2-D21-08",
            "D21-12",
            "W4-D21-01",
            "W4-D21-12",
            "U-P4-10",
            "D21-W6-10",
            "U-P6-11",
            "U-P7-13",
            "U-P8-04",
        ] {
            assert!(ids.iter().any(|value| value == id), "missing {id}");
        }
    }
    #[test]
    fn section_selection_fails_closed_and_stops_at_next_section() {
        let source = "## 5. first\n| row |\n### 5.1 child\nchild\n## 6. next\nother\n";
        let found = section(source, 5).expect("section");
        assert!(found.contains("child"));
        assert!(!found.contains("other"));
        assert!(section(source, 7).is_err());
    }
    #[test]
    fn supplied_empty_path_fails_closed() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
        let json = fs::read_to_string(root.join("testdata/audit/trees.json")).unwrap();
        let trees: PinnedTrees = serde_json::from_str(&json).unwrap();
        let error = extract_required_ids(&trees, std::ffi::OsStr::new("")).unwrap_err();
        assert!(error.0.contains("git executable not found"));
    }

    #[test]
    fn nonexistent_source_tree_fails_closed() {
        let trees = PinnedTrees {
            riela: TreePin {
                path: PathBuf::from("/missing-noko-audit-tree"),
                revision: "53f3a229".into(),
            },
            vemna: TreePin {
                path: PathBuf::from("/missing-noko-audit-tree"),
                revision: "12345678".into(),
            },
            noko: PathBuf::from("."),
            companions: vec![],
        };
        assert!(extract_required_ids(&trees, std::ffi::OsStr::new("")).is_err());
        assert!(extract_required_defect_ids(&trees, std::ffi::OsStr::new("")).is_err());
        assert!(
            audit(
                &trees,
                &Ledgers::default(),
                &GateEvidence::default(),
                std::ffi::OsStr::new("")
            )
            .is_err()
        );
    }
}
