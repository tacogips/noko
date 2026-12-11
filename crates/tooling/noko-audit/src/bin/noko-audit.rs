use noko_audit::evidence::EvidenceInputs;
use noko_audit::ledger::load_ledgers;
use noko_audit::live::{LiveDecisions, LiveLedger, validate_live};
use noko_audit::{
    AuditError, AuditReport, GateEvidence, PinnedTrees, audit_with_evidence, extract_required_ids,
};
use std::{
    collections::HashMap,
    ffi::OsStr,
    fs,
    path::{Path, PathBuf},
    process::ExitCode,
};

const USAGE: &str = "usage: noko-audit check --trees <trees.json> [--vemna-root <dir>] --ledgers <dir> --search-path <PATHLIST> --nextest-list <json> --matrix <file> --root <dir> --head <rev> --decisions <file> [--report <out.json>]\n       noko-audit skeleton --trees <trees.json> [--vemna-root <dir>] --ledgers <dir> --search-path <PATHLIST> --prefix <p>\n       noko-audit live --ledger <file> --decisions <file> --root <dir>";

struct Args {
    command: String,
    values: HashMap<String, String>,
}

fn parse_args(args: impl Iterator<Item = String>) -> Result<Args, String> {
    let mut args = args;
    let command = args.next().ok_or_else(|| USAGE.to_owned())?;
    if command != "check" && command != "skeleton" && command != "live" && command != "matrix" {
        return Err(USAGE.into());
    }
    let mut values = HashMap::new();
    while let Some(flag) = args.next() {
        let allowed: &[&str] = match command.as_str() {
            "check" => &[
                "--trees",
                "--vemna-root",
                "--ledgers",
                "--search-path",
                "--nextest-list",
                "--report",
                "--matrix",
                "--root",
                "--head",
                "--decisions",
            ],
            "live" => &["--ledger", "--decisions", "--root"],
            "matrix" => &["--matrix", "--root", "--head", "--decisions", "--signoff"],
            _ => &[
                "--trees",
                "--vemna-root",
                "--ledgers",
                "--search-path",
                "--prefix",
            ],
        };
        if !allowed.contains(&flag.as_str()) {
            return Err(format!("unknown option {flag}\n{USAGE}"));
        }
        let value = args
            .next()
            .filter(|v| !v.starts_with("--"))
            .ok_or_else(|| format!("missing value for {flag}\n{USAGE}"))?;
        if values.insert(flag.clone(), value).is_some() {
            return Err(format!("duplicate option {flag}"));
        }
    }
    let required = if command == "check" {
        vec![
            "--trees",
            "--ledgers",
            "--search-path",
            "--nextest-list",
            "--matrix",
            "--root",
            "--head",
            "--decisions",
        ]
    } else if command == "matrix" {
        vec!["--matrix", "--root", "--head", "--decisions"]
    } else if command == "live" {
        vec!["--ledger", "--decisions", "--root"]
    } else {
        vec!["--trees", "--ledgers", "--search-path", "--prefix"]
    };
    for key in required {
        if !values.contains_key(key) {
            return Err(format!("missing {key}\n{USAGE}"));
        }
    }
    Ok(Args { command, values })
}

fn read_trees(path: &str, root: Option<&str>) -> Result<PinnedTrees, AuditError> {
    let text = fs::read_to_string(path).map_err(|e| AuditError(format!("{path}: {e}")))?;
    let mut trees: PinnedTrees =
        serde_json::from_str(&text).map_err(|e| AuditError(format!("{path}: {e}")))?;
    trees.resolve_tree_roots(root.map(Path::new))?;
    Ok(trees)
}

fn print_lists(report: &AuditReport) -> Result<(), AuditError> {
    let value = serde_json::to_value(report).map_err(|e| AuditError(e.to_string()))?;
    if let Some(object) = value.as_object() {
        for (name, value) in object {
            if let Some(items) = value.as_array().filter(|items| !items.is_empty()) {
                println!("{name}:");
                for item in items {
                    println!("  {}", item.as_str().unwrap_or("<invalid>"));
                }
            }
        }
    }
    Ok(())
}

fn run(args: Args) -> Result<u8, AuditError> {
    if args.command == "matrix" {
        let bytes = fs::read(&args.values["--matrix"]).map_err(|e| AuditError(e.to_string()))?;
        let matrix: noko_audit::matrix::Matrix =
            toml::from_str(std::str::from_utf8(&bytes).map_err(|e| AuditError(e.to_string()))?)
                .map_err(|e| AuditError(e.to_string()))?;
        let decisions = fs::read_to_string(&args.values["--decisions"])
            .map_err(|e| AuditError(e.to_string()))?;
        let missing = noko_audit::matrix::unsatisfied(
            &matrix,
            Path::new(&args.values["--root"]),
            &args.values["--head"],
            &decisions,
        );
        for id in &missing {
            println!("unsatisfied: {id}");
        }
        if let Some(path) = args.values.get("--signoff") {
            let text = fs::read_to_string(path).map_err(|e| AuditError(e.to_string()))?;
            let signoff: noko_audit::matrix::Signoff =
                toml::from_str(&text).map_err(|e| AuditError(e.to_string()))?;
            let signed = noko_audit::matrix::validate_signoff(
                &signoff,
                &bytes,
                &matrix,
                &missing,
                &args.values["--head"],
                &decisions,
            )
            .map_err(AuditError)?;
            if !signed {
                println!("unsatisfied: owner-signoff");
                return Ok(1);
            }
        }
        return Ok(u8::from(!missing.is_empty()));
    }
    if args.command == "live" {
        let ledger =
            fs::read_to_string(&args.values["--ledger"]).map_err(|e| AuditError(e.to_string()))?;
        let ledger: LiveLedger = toml::from_str(&ledger).map_err(|e| AuditError(e.to_string()))?;
        let decisions = fs::read_to_string(&args.values["--decisions"])
            .map_err(|e| AuditError(e.to_string()))?;
        let report = validate_live(
            &ledger.case,
            &LiveDecisions {
                text: &decisions,
                root: Path::new(&args.values["--root"]),
            },
        );
        println!(
            "{}",
            serde_json::to_string_pretty(&report).map_err(|e| AuditError(e.to_string()))?
        );
        return Ok(u8::from(!report.ready));
    }
    let trees = read_trees(
        &args.values["--trees"],
        args.values.get("--vemna-root").map(String::as_str),
    )?;
    let ledgers = load_ledgers(Path::new(&args.values["--ledgers"]))?;
    let path = OsStr::new(&args.values["--search-path"]);
    if args.command == "skeleton" {
        let prefix = &args.values["--prefix"];
        for id in extract_required_ids(&trees, path)?
            .into_iter()
            .filter(|id| id.starts_with(prefix) && !ledgers.rows.iter().any(|row| row.id == *id))
        {
            let quoted = toml::Value::String(id).to_string();
            println!("[[row]]\nid = {quoted}\n# disposition = TODO\n");
        }
        return Ok(0);
    }
    let matrix_text =
        fs::read_to_string(&args.values["--matrix"]).map_err(|e| AuditError(e.to_string()))?;
    let matrix: noko_audit::matrix::Matrix =
        toml::from_str(&matrix_text).map_err(|e| AuditError(e.to_string()))?;
    let decisions =
        fs::read_to_string(&args.values["--decisions"]).map_err(|e| AuditError(e.to_string()))?;
    let clean = |id: &str| {
        matrix
            .area
            .iter()
            .flat_map(|a| &a.gate)
            .find(|g| g.id == id)
            .is_some_and(|g| {
                noko_audit::matrix::gate_satisfied(
                    g,
                    Path::new(&args.values["--root"]),
                    &args.values["--head"],
                    &decisions,
                )
            })
    };
    let gates = GateEvidence {
        formal_clean: clean("formal-verify"),
        archtest_clean: clean("archtest"),
        supply_chain_clean: clean("supply-chain"),
    };
    let evidence = EvidenceInputs {
        nextest_list: PathBuf::from(&args.values["--nextest-list"]),
    };
    let report = audit_with_evidence(&trees, &ledgers, &gates, path, &evidence)?;
    if let Some(path) = args.values.get("--report") {
        let json = serde_json::to_string_pretty(&report).map_err(|e| AuditError(e.to_string()))?;
        fs::write(path, format!("{json}\n")).map_err(|e| AuditError(format!("{path}: {e}")))?;
    }
    if report.ready {
        Ok(0)
    } else {
        print_lists(&report)?;
        Ok(1)
    }
}

fn main() -> ExitCode {
    // Only argv is consulted; all configuration and evidence is supplied explicitly.
    let args = match parse_args(std::env::args().skip(1)) {
        Ok(args) => args,
        Err(e) => {
            eprintln!("{e}");
            return ExitCode::from(2);
        }
    };
    match run(args) {
        Ok(code) => ExitCode::from(code),
        Err(e) => {
            eprintln!("{e}");
            ExitCode::from(3)
        }
    }
}

#[cfg(test)]
mod tree_root_tests {
    use super::*;

    #[test]
    fn placeholders_require_and_use_an_explicit_absolute_root() {
        let text = include_str!("../../../../../testdata/audit/trees.json");
        let mut trees: PinnedTrees = serde_json::from_str(text).unwrap();
        assert!(trees.resolve_tree_roots(None).is_err());
        assert!(
            trees
                .resolve_tree_roots(Some(Path::new("relative")))
                .is_err()
        );
        trees
            .resolve_tree_roots(Some(Path::new("/fixture")))
            .unwrap();
        assert_eq!(trees.vemna.path, Path::new("/fixture"));
        assert_eq!(
            trees.riela.path,
            Path::new("/fixture/tmp/upstream/riela-53f3a229")
        );
        assert!(
            trees
                .companions
                .iter()
                .all(|pin| pin.path.starts_with("/fixture"))
        );
    }

    #[test]
    fn tree_root_option_is_optional_and_accepted_for_inventory_commands() {
        for command in ["check", "skeleton"] {
            let mut argv = vec![
                command,
                "--trees",
                "pins",
                "--ledgers",
                "ledgers",
                "--search-path",
                "path",
            ];
            if command == "check" {
                argv.extend([
                    "--nextest-list",
                    "list",
                    "--matrix",
                    "matrix",
                    "--root",
                    "root",
                    "--head",
                    "head",
                    "--decisions",
                    "decisions",
                ]);
            } else {
                argv.extend(["--prefix", "prefix"]);
            }
            assert!(parse_args(argv.iter().map(|s| (*s).to_owned())).is_ok());
            argv.extend(["--vemna-root", "/fixture"]);
            let args = parse_args(argv.iter().map(|s| (*s).to_owned())).unwrap();
            assert_eq!(args.values["--vemna-root"], "/fixture");
        }
    }
}
