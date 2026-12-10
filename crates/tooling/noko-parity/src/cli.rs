mod coverage_cmd;

use noko_parity::{
    Baseline, CaseEvidence, Difference, InventoryRow, Netguard, ParityCase, ParityVerdict,
    PinnedProduct, ProductRunner,
    compare::{Comparator, RecordedEvidence},
    inventory,
    normalize::{NormalizationContext, Term},
    report::{EvidencePaths, MatrixEntry, MatrixReport, ProductRevision, Revisions},
    runner::ChildProductRunner,
};
use serde::Deserialize;
use std::{
    collections::{BTreeMap, BTreeSet},
    error::Error,
    ffi::OsString,
    fs, io,
    path::{Path, PathBuf},
    process::Command,
    time::{SystemTime, UNIX_EPOCH},
};

type Result<T> = std::result::Result<T, Box<dyn Error>>;
#[derive(Deserialize)]
struct Rows {
    row: Vec<InventoryRow>,
}
#[derive(Deserialize)]
struct Differences {
    difference: Vec<Difference>,
}
#[derive(Deserialize)]
struct Terms {
    terms: Vec<Term>,
}

fn invalid(message: impl Into<String>) -> Box<dyn Error> {
    io::Error::other(message.into()).into()
}
fn override_differences(
    case: &ParityCase,
    differences: &[Difference],
) -> Result<Vec<noko_parity::DifferenceId>> {
    let mut ids = Vec::new();
    for step in &case.steps {
        if let noko_parity::Step::Configured { options, .. } = step {
            let has_override = options.args_noko.is_some()
                || options.args_riela.is_some()
                || options.env_noko.is_some()
                || options.env_riela.is_some();
            if has_override || options.difference.is_some() {
                let id = options
                    .difference
                    .as_deref()
                    .ok_or_else(|| invalid("step override requires difference"))?;
                let difference = differences
                    .iter()
                    .find(|d| d.id.0 == id && d.case_ids.contains(&case.id))
                    .ok_or_else(|| {
                        invalid(format!(
                            "step override difference {id} does not cover case {}",
                            case.id.0
                        ))
                    })?;
                if !ids.contains(&difference.id) {
                    ids.push(difference.id.clone());
                }
            }
        }
    }
    Ok(ids)
}

fn override_verdict(
    verdict: ParityVerdict,
    ids: &[noko_parity::DifferenceId],
    differences: &[Difference],
) -> ParityVerdict {
    if !matches!(verdict, ParityVerdict::Pass) || ids.is_empty() {
        return verdict;
    }
    // Prefer a proposed difference when several overrides require ratification.
    let proposed = ids.iter().find(|id| {
        differences
            .iter()
            .any(|d| &d.id == *id && d.decision_ref.starts_with("PROPOSED:"))
    });
    match proposed {
        Some(id) => ParityVerdict::ProposedDifference {
            difference: id.clone(),
        },
        None => ParityVerdict::IntendedDifference {
            difference: ids[0].clone(),
        },
    }
}
fn baseline() -> Result<Baseline> {
    Ok(toml::from_str(&fs::read_to_string(
        "testdata/parity/baseline.toml",
    )?)?)
}
fn digest(path: &Path) -> Result<String> {
    let data = fs::read(path)?;
    Ok(ring::digest::digest(&ring::digest::SHA256, &data)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect())
}
fn command_output(program: &str, args: &[&str]) -> Result<String> {
    let out = Command::new(program).args(args).output()?;
    if !out.status.success() {
        return Err(invalid(format!(
            "{program} failed: {}",
            String::from_utf8_lossy(&out.stderr)
        )));
    }
    Ok(String::from_utf8(out.stdout)?.trim().to_owned())
}
fn source_revision() -> Result<(String, String)> {
    let revision = command_output("git", &["rev-parse", "HEAD"])?;
    let diff = Command::new("git")
        .args(["diff", "--binary", "HEAD", "--"])
        .output()?;
    let untracked = Command::new("git")
        .args(["ls-files", "--others", "--exclude-standard", "-z"])
        .output()?;
    if !diff.status.success() || !untracked.status.success() {
        return Err(invalid("cannot inspect worktree changes"));
    }
    if diff.stdout.is_empty() && untracked.stdout.is_empty() {
        return Ok((revision.clone(), revision));
    }
    let mut hash = ring::digest::Context::new(&ring::digest::SHA256);
    hash.update(&diff.stdout);
    for name in untracked
        .stdout
        .split(|b| *b == 0)
        .filter(|name| !name.is_empty())
    {
        hash.update(&(name.len() as u64).to_be_bytes());
        hash.update(name);
        let path = std::str::from_utf8(name)?;
        let bytes = fs::read(path)?;
        hash.update(&(bytes.len() as u64).to_be_bytes());
        hash.update(&bytes);
    }
    let suffix: String = hash
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    Ok((format!("{revision}-dirty+{suffix}"), revision))
}
fn observed(
    base: &Baseline,
    vemna_root: Option<&Path>,
) -> BTreeMap<String, (String, String, String)> {
    let rev = command_output("git", &["rev-parse", "HEAD"]).unwrap_or_default();
    let audit_inventory = fs::read("testdata/audit/trees.json")
        .ok()
        .and_then(|b| serde_json::from_slice::<noko_audit::PinnedTrees>(&b).ok())
        .and_then(|mut trees| {
            trees.resolve_tree_roots(vemna_root).ok()?;
            let head = command_output(
                "git",
                &["-C", trees.riela.path.to_str()?, "rev-parse", "HEAD"],
            )
            .ok()?;
            (head == trees.riela.revision).then_some(head)
        })
        .unwrap_or_default();
    let mut map = BTreeMap::new();
    for p in [&base.noko, &base.riela]
        .into_iter()
        .chain(base.companions.iter())
    {
        let source = if p.name == "noko" {
            rev.clone()
        } else if p.name == "riela" {
            command_output("git", &["-C", "../riela", "rev-parse", "HEAD"]).unwrap_or_default()
        } else if p.source_rev == "unavailable" {
            "unavailable".to_owned()
        } else {
            String::new()
        };
        let inventory = if p.name == "noko" {
            rev.clone()
        } else if p.name == "riela" {
            audit_inventory.clone()
        } else if p.inventory_rev == "unavailable" {
            "unavailable".to_owned()
        } else {
            String::new()
        };
        map.insert(
            p.name.clone(),
            (
                source,
                inventory,
                digest(&p.binary_path).unwrap_or_default(),
            ),
        );
    }
    map
}
fn verify_baseline(base: &Baseline, vemna_root: Option<&Path>) -> Result<()> {
    let actual = observed(base, vemna_root);
    let mut errors = Vec::new();
    for p in [&base.noko, &base.riela]
        .into_iter()
        .chain(base.companions.iter())
    {
        if p.name == "noko" && p.sha256 == "per-run" {
            continue;
        }
        if !actual.get(&p.name).is_some_and(|(s, i, d)| {
            s == &p.source_rev
                && i == &p.inventory_rev
                && d.eq_ignore_ascii_case(&p.sha256)
                && d.len() == 64
        }) {
            errors.push(format!("stale baseline {}", p.name));
        }
    }
    if errors.is_empty() {
        println!("baseline verified");
        Ok(())
    } else {
        Err(invalid(errors.join("\n")))
    }
}
fn update_baseline() -> Result<()> {
    let status = Command::new("cargo")
        .args(["build", "--release", "--locked", "--offline"])
        .status()?;
    if !status.success() {
        return Err(invalid(format!("release build failed: {status}")));
    }
    let rev = command_output("git", &["rev-parse", "HEAD"])?;
    let base = baseline()?;
    if base.noko.sha256 == "per-run" {
        println!("Noko baseline uses per-run provenance");
        return Ok(());
    }
    let sha = digest(&base.noko.binary_path)?;
    let path = Path::new("testdata/parity/baseline.toml");
    let text = fs::read_to_string(path)?;
    let mut in_noko = false;
    let mut seen = BTreeSet::new();
    let mut output = String::new();
    for line in text.lines() {
        if line.starts_with('[') {
            in_noko = line.trim() == "[noko]";
        }
        let replacement = if in_noko {
            line.split_once('=').and_then(|(key, _)| {
                let key = key.trim();
                let value = match key {
                    "source_rev" | "inventory_rev" => &rev,
                    "sha256" => &sha,
                    _ => return None,
                };
                seen.insert(key.to_owned());
                Some(format!("{key} = \"{value}\""))
            })
        } else {
            None
        };
        output.push_str(replacement.as_deref().unwrap_or(line));
        output.push('\n');
    }
    if seen.len() != 3 {
        return Err(invalid("baseline noko fields missing"));
    }
    fs::write(path, output)?;
    println!("updated noko baseline");
    Ok(())
}
fn differences() -> Result<Vec<Difference>> {
    load_differences(
        Path::new("testdata/parity/differences.toml"),
        Path::new("testdata/parity/differences"),
    )
}
fn load_differences(base: &Path, overlays: &Path) -> Result<Vec<Difference>> {
    let mut paths = vec![base.to_path_buf()];
    files(overlays, &mut paths)?;
    paths.sort();
    let mut result = Vec::new();
    let mut ids = BTreeSet::new();
    for path in paths {
        let text = match fs::read_to_string(&path) {
            Ok(text) => text,
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            Err(e) => return Err(e.into()),
        };
        for difference in toml::from_str::<Differences>(&text)?.difference {
            if !ids.insert(difference.id.0.clone()) {
                return Err(invalid(format!("duplicate difference {}", difference.id.0)));
            }
            result.push(difference);
        }
    }
    Ok(result)
}
fn required(path: &std::ffi::OsStr, vemna_root: Option<&Path>) -> Result<BTreeSet<String>> {
    Ok(inventory::required_ids(
        Path::new("."),
        Path::new("testdata/audit/trees.json"),
        vemna_root,
        path,
    )?)
}
fn files(root: &Path, out: &mut Vec<PathBuf>) -> Result<()> {
    if !root.exists() {
        return Ok(());
    }
    for entry in fs::read_dir(root)? {
        let entry = entry?;
        let path = entry.path();
        if entry.file_type()?.is_dir() {
            files(&path, out)?;
        } else if path.extension().is_some_and(|e| e == "toml") {
            out.push(path);
        }
    }
    Ok(())
}
fn matches(pattern: &[u8], text: &[u8]) -> bool {
    match pattern.split_first() {
        None => text.is_empty(),
        Some((&b'*', rest)) => {
            matches(rest, text) || (!text.is_empty() && matches(pattern, &text[1..]))
        }
        Some((&b'?', rest)) => !text.is_empty() && matches(rest, &text[1..]),
        Some((&b, rest)) => text.first() == Some(&b) && matches(rest, &text[1..]),
    }
}
fn cases(pattern: Option<&str>) -> Result<Vec<ParityCase>> {
    let mut paths = Vec::new();
    for root in ["testdata/parity/features", "testdata/parity/plugins"] {
        files(Path::new(root), &mut paths)?;
    }
    paths.sort();
    let mut result = Vec::new();
    let mut ids = BTreeSet::new();
    for path in paths {
        let c: ParityCase = toml::from_str(&fs::read_to_string(path)?)?;
        if !ids.insert(c.id.0.clone()) {
            return Err(invalid(format!("duplicate case {}", c.id.0)));
        }
        if c.id.0.is_empty()
            || !c
                .id
                .0
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        {
            return Err(invalid(format!("invalid case id {}", c.id.0)));
        }
        if pattern.is_none_or(|p| {
            p.split(',')
                .any(|glob| matches(glob.trim().as_bytes(), c.id.0.as_bytes()))
        }) {
            result.push(c);
        }
    }
    if result.is_empty() {
        return Err(invalid("no matching parity cases"));
    }
    Ok(result)
}
fn revision(p: &PinnedProduct) -> ProductRevision {
    ProductRevision {
        revision: p.source_rev.clone(),
        sha256: p.sha256.clone(),
    }
}
fn current_run() -> Result<PathBuf> {
    let name = SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos();
    let dir = PathBuf::from(format!("target/parity/runs/{name}-{}", std::process::id()));
    fs::create_dir_all(&dir)?;
    Ok(dir)
}
fn runner(dir: &Path, home: &Option<OsString>) -> ChildProductRunner {
    let mut r = ChildProductRunner::new(dir);
    r.real_home = home.as_ref().map(PathBuf::from);
    r
}
fn evidence_path(product: &str, case: &str) -> PathBuf {
    PathBuf::from(product).join(case).join("evidence.json")
}
fn verify_case_companions(base: &Baseline, case: &ParityCase) -> std::result::Result<(), String> {
    for name in &case.companions {
        let pinned = base
            .companions
            .iter()
            .find(|item| &item.name == name)
            .ok_or_else(|| format!("companion {name} is not in the baseline"))?;
        let actual =
            digest(&pinned.binary_path).map_err(|_| format!("companion {name} is unavailable"))?;
        if pinned.sha256.len() != 64 || !actual.eq_ignore_ascii_case(&pinned.sha256) {
            return Err(format!(
                "companion {name} binary digest differs from baseline"
            ));
        }
    }
    Ok(())
}
fn execute(
    pattern: Option<&str>,
    platform: Option<&str>,
    jobs: usize,
    record: bool,
    home: &Option<OsString>,
) -> Result<()> {
    let host_platform = format!(
        "{}-{}",
        match std::env::consts::OS {
            "macos" => "darwin",
            os => os,
        },
        match std::env::consts::ARCH {
            "aarch64" => "arm64",
            arch => arch,
        }
    );
    if platform.is_some_and(|p| p != host_platform) {
        return Err(invalid(format!(
            "platform does not match host {host_platform}"
        )));
    }
    if jobs == 0 {
        return Err(invalid("jobs must be positive"));
    }
    if record && !cfg!(target_os = "macos") {
        return Err(invalid("record is only available on macOS"));
    }
    let mut base = baseline()?;
    if !record && base.noko.sha256 == "per-run" {
        base.noko.sha256 = digest(&base.noko.binary_path).map_err(|e| {
            invalid(format!(
                "cannot read Noko binary: {e}; run mise run parity:build-noko"
            ))
        })?;
        (base.noko.source_rev, base.noko.inventory_rev) = source_revision()?;
    }
    if record && !base.riela.binary_path.is_file() {
        return Err(invalid("record requires the live pinned Riela binary"));
    }
    let list = cases(pattern)?;
    if !cfg!(target_os = "macos") && list.iter().any(|case| case.netguard == Netguard::Proxy) {
        return Err(invalid(
            "proxy recorder requires a loopback-capable network guard on this platform",
        ));
    }
    let dir = current_run()?;
    let runner = runner(&dir, home);
    let baseline_digest = digest(Path::new("testdata/parity/baseline.toml"))?;
    let differences = differences()?;
    let terms = match fs::read_to_string("testdata/parity/terms.toml") {
        Ok(text) => toml::from_str::<Terms>(&text)?.terms,
        Err(e) if e.kind() == io::ErrorKind::NotFound => Vec::new(),
        Err(e) => return Err(e.into()),
    };
    let mut entries = Vec::new();
    let mut failed = false;
    for chunk in list.chunks(jobs) {
        let results = std::thread::scope(|scope| {
            let base = &base;
            let runner = &runner;
            let baseline_digest = &baseline_digest;
            let differences = &differences;
            let terms = &terms;
            let dir = &dir;
            let host_platform = &host_platform;
            let handles = chunk
                .iter()
                .map(|case| {
                    scope.spawn(move || {
                            let result = (|| -> Result<Option<MatrixEntry>> {
                                let step_differences = override_differences(case, differences)?;
                                let riela_path = PathBuf::from(format!(
                                    "testdata/parity/expected/{}.riela.json",
                                    case.id.0
                                ));
                                let companion_check = verify_case_companions(base, case);
                                let noko_only = case.products == ["noko"];
                                if record && noko_only {
                                    return Ok(None);
                                }
                                let riela: std::result::Result<CaseEvidence, String> = if noko_only
                                {
                                    Err("upstream absent".into())
                                } else if let Err(error) = &companion_check {
                                    Err(error.clone())
                                } else if base.riela.binary_path.is_file() {
                                    if digest(&base.riela.binary_path)? != base.riela.sha256 {
                                        Err("Riela binary digest differs from baseline".into())
                                    } else {
                                        let mut reference_runner = runner.clone();
                                        reference_runner.expected_reference_timeouts = case.steps.iter().enumerate().filter_map(|(index, step)| {
                                            let noko_parity::Step::Configured { options, .. } = step else { return None; };
                                            let id = options.difference.as_deref()?;
                                            differences.iter().any(|difference| difference.id.0 == id && difference.case_ids.contains(&case.id) && difference.expected_reference == Some(noko_parity::ExpectedReference::Timeout)).then_some(index)
                                        }).collect();
                                        reference_runner
                                            .run_case(&base.riela, case)
                                            .map_err(|e| e.to_string())
                                    }
                                } else {
                                    noko_parity::compare::read_recorded(
                                        &riela_path,
                                        baseline_digest,
                                    )
                                };
                                if record {
                                    let r = riela.map_err(invalid)?;
                                    fs::create_dir_all("testdata/parity/expected")?;
                                    fs::write(
                                        riela_path,
                                        serde_json::to_vec_pretty(&RecordedEvidence {
                                            baseline_digest: baseline_digest.to_string(),
                                            evidence: r,
                                        })?,
                                    )?;
                                    return Ok(None);
                                }
                                let noko = if let Err(error) = &companion_check {
                                    Err(error.clone())
                                } else if digest(&base.noko.binary_path).ok().as_deref()
                                    == Some(&base.noko.sha256)
                                {
                                    runner.run_case(&base.noko, case).map_err(|e| e.to_string())
                                } else {
                                    Err("Noko binary digest differs from baseline".into())
                                };
                                let mut evaluated = Vec::new();
                                let verdict = match (&riela, &noko) {
                                    (_, Ok(n)) if noko_only => {
                                        evaluated.extend(case.compare.first().cloned());
                                        Comparator {
                                            netguard_available: true,
                                            riela_sha256: String::new(),
                                            noko_sha256: base.noko.sha256.clone(),
                                            normalization: NormalizationContext::default(),
                                            expected: BTreeMap::new(),
                                            differences: differences.to_vec(),
                                        }
                                        .compare_upstream_absent(case, n)
                                    }
                                    (Ok(r), Ok(n)) => {
                                        let expected_path = PathBuf::from(format!(
                                            "testdata/parity/expected/{}.noko.json",
                                            case.id.0
                                        ));
                                        let expected = if expected_path.is_file() {
                                            serde_json::from_slice::<
                                                BTreeMap<String, serde_json::Value>,
                                            >(
                                                &fs::read(expected_path)?
                                            )?
                                        } else {
                                            BTreeMap::new()
                                        };
                                        let cmp = Comparator {
                                            netguard_available: true,
                                            riela_sha256: base.riela.sha256.clone(),
                                            noko_sha256: base.noko.sha256.clone(),
                                            normalization: NormalizationContext {
                                                terms: terms.to_vec(),
                                                ..NormalizationContext::default()
                                            },
                                            expected,
                                            differences: differences.to_vec(),
                                        };
                                        cmp.compare_traced(case, r, n, &mut evaluated)
                                            .unwrap_or_else(|e| ParityVerdict::Inconclusive {
                                                reason: e.to_string(),
                                            })
                                    }
                                    (Err(e), _) | (_, Err(e)) => {
                                        ParityVerdict::Inconclusive { reason: e.clone() }
                                    }
                                };
                                let verdict =
                                    override_verdict(verdict, &step_differences, differences);
                                let rp = if riela.is_ok() {
                                    let path = evidence_path("riela", &case.id.0);
                                    if !dir.join(&path).exists() {
                                        fs::create_dir_all(
                                            dir.join(&path)
                                                .parent()
                                                .ok_or_else(|| invalid("invalid path"))?,
                                        )?;
                                        fs::write(
                                            dir.join(&path),
                                            serde_json::to_vec_pretty(
                                                riela.as_ref().map_err(|e| invalid(e.clone()))?,
                                            )?,
                                        )?;
                                    }
                                    Some(path)
                                } else {
                                    None
                                };
                                Ok(Some(MatrixEntry {
                                    case: case.id.clone(),
                                    platform: host_platform.clone(),
                                    revisions: Revisions {
                                        riela: (!noko_only).then(|| revision(&base.riela)),
                                        noko: revision(&base.noko),
                                    },
                                    verdict,
                                    comparisons: evaluated,
                                    step_differences,
                                    evidence_paths: EvidencePaths {
                                        riela: rp,
                                        noko: noko.ok().map(|_| evidence_path("noko", &case.id.0)),
                                    },
                                }))
                            })();
                            result.map_err(|e| e.to_string())
                        })
                })
                .collect::<Vec<_>>();
            handles
                .into_iter()
                .map(|h| {
                    h.join()
                        .map_err(|_| "case worker panicked".to_owned())
                        .and_then(|r| r)
                })
                .collect::<Vec<_>>()
        });
        for result in results {
            if let Some(entry) = result.map_err(invalid)? {
                failed |= matches!(
                    entry.verdict,
                    ParityVerdict::Mismatch { .. } | ParityVerdict::Inconclusive { .. }
                );
                entries.push(entry);
            }
        }
    }
    if !record {
        let matrix = MatrixReport::new(entries)?;
        fs::write(dir.join("matrix.json"), matrix.to_json()?)?;
        fs::write(dir.join("SUMMARY.md"), matrix.summary())?;
        println!("{}", dir.display());
        if failed {
            return Err(invalid("parity run contains failing or inconclusive cases"));
        }
    }
    Ok(())
}
fn option(args: &[String], key: &str) -> Result<Option<String>> {
    let mut result = None;
    let mut i = 0;
    while i < args.len() {
        if args[i] == key {
            if result.is_some() || i + 1 == args.len() {
                return Err(invalid(format!("invalid {key}")));
            }
            result = Some(args[i + 1].clone());
            i += 2;
        } else {
            i += 1;
        }
    }
    Ok(result)
}
fn validate_args(args: &[String], allowed: &[&str]) -> Result<()> {
    let mut i = 0;
    while i < args.len() {
        if !allowed.contains(&args[i].as_str()) || i + 1 == args.len() {
            return Err(invalid(format!("unexpected argument {}", args[i])));
        }
        i += 2;
    }
    Ok(())
}
pub fn run(home: Option<OsString>, path: OsString, args: Vec<String>) -> Result<()> {
    match args.first().map(String::as_str) {
        Some("baseline") if args.len() >= 2 => {
            validate_args(&args[2..], &["--vemna-root"])?;
            let root = option(&args[2..], "--vemna-root")?;
            match args[1].as_str() {
                "verify" => verify_baseline(&baseline()?, root.as_deref().map(Path::new)),
                "update" if root.is_none() => update_baseline(),
                _ => Err(invalid(
                    "expected baseline verify [--vemna-root DIR]|update",
                )),
            }
        }
        Some("inventory") if args.len() >= 2 && args[1] == "emit" => {
            validate_args(&args[2..], &["--vemna-root"])?;
            let root = option(&args[2..], "--vemna-root")?;
            print!(
                "{}",
                inventory::emit(&inventory::draft(required(
                    &path,
                    root.as_deref().map(Path::new)
                )?))?
            );
            Ok(())
        }
        Some("coverage") if args.len() == 2 && matches!(args[1].as_str(), "--help" | "-h") => {
            println!(
                "usage: noko-parity coverage [--run DIR] [--rows GLOB[,GLOB...]] [--area NAME[,NAME...]] [--vemna-root DIR]"
            );
            Ok(())
        }
        Some("coverage") => {
            validate_args(&args[1..], &["--run", "--rows", "--area", "--vemna-root"])?;
            coverage_cmd::run(
                option(&args[1..], "--run")?.as_deref(),
                option(&args[1..], "--rows")?.as_deref(),
                option(&args[1..], "--area")?.as_deref(),
                option(&args[1..], "--vemna-root")?
                    .as_deref()
                    .map(Path::new),
                &path,
            )
        }
        Some("record") => {
            validate_args(&args[1..], &["--case", "--product"])?;
            if option(&args[1..], "--product")?.as_deref() != Some("riela") {
                return Err(invalid("record requires --product riela"));
            }
            execute(
                option(&args[1..], "--case")?.as_deref(),
                None,
                1,
                true,
                &home,
            )
        }
        Some("run") => {
            validate_args(&args[1..], &["--case", "--platform", "--jobs"])?;
            let jobs = option(&args[1..], "--jobs")?.map_or(Ok(1), |v| v.parse::<usize>())?;
            execute(
                option(&args[1..], "--case")?.as_deref(),
                option(&args[1..], "--platform")?.as_deref(),
                jobs,
                false,
                &home,
            )
        }
        Some("report") if args.len() <= 2 => {
            let dir = if args.len() == 2 {
                PathBuf::from(&args[1])
            } else {
                let mut dirs = fs::read_dir("target/parity/runs")?
                    .filter_map(|e| e.ok().map(|e| e.path()))
                    .filter(|p| p.join("matrix.json").is_file())
                    .collect::<Vec<_>>();
                dirs.sort();
                dirs.pop()
                    .ok_or_else(|| invalid("no parity report available"))?
            };
            let matrix: MatrixReport = serde_json::from_slice(&fs::read(dir.join("matrix.json"))?)?;
            print!("{}", matrix.summary());
            Ok(())
        }
        _ => Err(invalid(
            "usage: noko-parity baseline verify|update | inventory emit | coverage [--run DIR] [--rows GLOB[,GLOB...]] [--area NAME[,NAME...]] [--vemna-root DIR] | record --product riela [--case GLOB[,GLOB...]] | run [--case GLOB[,GLOB...]] [--platform PLATFORM] [--jobs N] | report DIR",
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn step_difference_does_not_hide_failing_noko_contract() {
        let case: ParityCase = toml::from_str(
            r#"
id = "case"
products = ["noko", "riela"]
netguard = "sandbox"
mocks = []
normalize = []
[[steps]]
kind = "cli"
args = ["test"]
args_riela = ["other"]
difference = "DIFF-A"
timeout_ms = 1000
[[compare]]
projection = "/steps/0/exit"
rule = "noko-contract"
"#,
        )
        .unwrap();
        let source = "[[difference]]\nid='DIFF-A'\ncase_ids=['case']\nclass='d25-superseded'\ndecision_ref='PROPOSED: review'\norigin='test'\nreason='test'\ntest='case'\n[difference.expected_noko]\nexit=3\nerror_class='none'\nstdout_contract='literal:'\n";
        let differences = toml::from_str::<Differences>(source).unwrap().difference;
        let ids = override_differences(&case, &differences).unwrap();
        let step: noko_parity::StepEvidence = serde_json::from_value(serde_json::json!({
            "exit": 2, "stdout": "", "stderr": "", "events": [],
            "api_responses": [], "fs_snapshot": {}, "mock_trace": [],
            "exec_log": [], "egress_log": []
        }))
        .unwrap();
        let riela = CaseEvidence {
            case_id: case.id.clone(),
            product: "riela".into(),
            binary_sha256: "r".into(),
            steps: vec![step.clone()],
        };
        let noko = CaseEvidence {
            case_id: case.id.clone(),
            product: "noko".into(),
            binary_sha256: "n".into(),
            steps: vec![step],
        };
        let comparator = Comparator {
            netguard_available: true,
            riela_sha256: "r".into(),
            noko_sha256: "n".into(),
            normalization: NormalizationContext::default(),
            expected: BTreeMap::from([("/steps/0/exit".into(), serde_json::json!(3))]),
            differences: differences.clone(),
        };
        let verdict = comparator
            .compare_traced(&case, &riela, &noko, &mut Vec::new())
            .unwrap();
        assert!(matches!(
            override_verdict(verdict, &ids, &differences),
            ParityVerdict::Mismatch { .. }
        ));
    }

    #[test]
    fn difference_overlays_merge_and_reject_duplicate_ids() {
        let home = noko_parity::sandbox::IsolatedHome::new(false).unwrap();
        let base = home.path("project/differences.toml");
        let overlays = home.path("project/differences");
        fs::create_dir(&overlays).unwrap();
        let source = "[[difference]]\nid='DIFF-A'\ncase_ids=['case']\nclass='d25-superseded'\ndecision_ref='doc'\norigin='test'\nreason='test'\ntest='case'\n[difference.expected_noko]\nexit=0\nerror_class='none'\nstdout_contract='literal:'\n";
        fs::write(&base, source).unwrap();
        fs::write(
            overlays.join("area.toml"),
            source
                .replace("DIFF-A", "DIFF-B")
                .replace("decision_ref='doc'", "decision_ref='PROPOSED: example'"),
        )
        .unwrap();
        let merged = load_differences(&base, &overlays).unwrap();
        assert_eq!(merged.len(), 2);
        assert!(
            merged
                .iter()
                .any(|d| d.decision_ref.starts_with("PROPOSED:"))
        );
        fs::write(overlays.join("duplicate.toml"), source).unwrap();
        assert!(
            load_differences(&base, &overlays)
                .unwrap_err()
                .to_string()
                .contains("duplicate difference DIFF-A")
        );
    }

    #[test]
    fn overrides_require_coverage_and_turn_pass_into_documented_verdict() {
        let case: ParityCase = toml::from_str(
            r#"
id = "case"
products = ["noko", "riela"]
netguard = "sandbox"
mocks = []
normalize = []
compare = []
[[steps]]
kind = "cli"
args = ["version"]
args_noko = ["--version"]
timeout_ms = 1000
difference = "DIFF-A"
"#,
        )
        .unwrap();
        let source = "[[difference]]\nid='DIFF-A'\ncase_ids=['case']\nclass='d25-superseded'\ndecision_ref='doc'\norigin='test'\nreason='test'\ntest='case'\n[difference.expected_noko]\nexit=0\nerror_class='none'\nstdout_contract='literal:'\n";
        let mut differences: Vec<Difference> =
            toml::from_str::<Differences>(source).unwrap().difference;
        let ids = override_differences(&case, &differences).unwrap();
        assert!(matches!(
            override_verdict(ParityVerdict::Pass, &ids, &differences),
            ParityVerdict::IntendedDifference { .. }
        ));
        differences[0].decision_ref = "PROPOSED: review".into();
        assert!(matches!(
            override_verdict(ParityVerdict::Pass, &ids, &differences),
            ParityVerdict::ProposedDifference { .. }
        ));
        assert!(matches!(
            override_verdict(
                ParityVerdict::Inconclusive {
                    reason: "failure".into()
                },
                &ids,
                &differences
            ),
            ParityVerdict::Inconclusive { .. }
        ));
        let mut no_override = case.clone();
        if let noko_parity::Step::Configured { options, .. } = &mut no_override.steps[0] {
            options.args_noko = None;
        }
        assert_eq!(
            override_differences(&no_override, &differences)
                .unwrap()
                .len(),
            1
        );
        differences[0].case_ids.clear();
        assert!(
            override_differences(&case, &differences)
                .unwrap_err()
                .to_string()
                .contains("does not cover case")
        );
    }

    #[test]
    fn required_companions_are_pinned_and_unrelated_ones_are_ignored() {
        let home = noko_parity::sandbox::IsolatedHome::new(false).unwrap();
        let binary = home.path("project/companion");
        fs::write(&binary, b"synthetic binary").unwrap();
        let pinned = PinnedProduct {
            name: "helper".into(),
            version: "test".into(),
            source_rev: "unavailable".into(),
            inventory_rev: "unavailable".into(),
            binary_path: binary.clone(),
            sha256: digest(&binary).unwrap(),
            platform: "test".into(),
        };
        let mut base = Baseline {
            noko: pinned.clone(),
            riela: pinned.clone(),
            companions: vec![pinned],
            toolchain: "test".into(),
            fixture_tree: "test".into(),
            reviewed_drift: vec![],
        };
        let mut case: ParityCase = toml::from_str(
            r#"
id = "example"
products = ["noko", "riela"]
netguard = "sandbox"
steps = []
mocks = []
normalize = []
compare = []
"#,
        )
        .unwrap();
        fs::remove_file(&binary).unwrap();
        assert!(verify_case_companions(&base, &case).is_ok());
        case.companions.push("helper".into());
        assert!(
            verify_case_companions(&base, &case)
                .unwrap_err()
                .contains("unavailable")
        );
        fs::write(&binary, b"modified binary").unwrap();
        assert!(
            verify_case_companions(&base, &case)
                .unwrap_err()
                .contains("digest differs")
        );
        base.companions[0].sha256 = digest(&binary).unwrap();
        assert!(verify_case_companions(&base, &case).is_ok());
        case.companions.push("unknown".into());
        assert!(
            verify_case_companions(&base, &case)
                .unwrap_err()
                .contains("not in the baseline")
        );
    }
}
