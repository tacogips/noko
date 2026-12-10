//! Command-line entry point for reproducible vector and manifest maintenance.
use std::path::{Path, PathBuf};
fn run() -> Result<(), String> {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let mut args = std::env::args().skip(1);
    match args.next().as_deref() {
        Some("coverage") => {
            print!("{}", noko_formal_harness::coverage::report(&root));
            Ok(())
        }
        Some("update-registry") => {
            let mut oracle = PathBuf::from("formal/.lake/build/bin/noko-oracle");
            while let Some(arg) = args.next() {
                match arg.as_str() {
                    "--oracle" => oracle = args.next().ok_or("missing oracle path")?.into(),
                    _ => return Err(format!("unknown argument {arg}")),
                }
            }
            if oracle.is_relative() { oracle = root.join(oracle); }
            let path = root.join("testdata/formal/registry.json");
            let version = noko_formal_harness::registry::RegistrySnapshot::load(&path)
                .map_err(|e| e.to_string())?.version;
            let snapshot = noko_formal_harness::registry::RegistrySnapshot::from_oracle(&oracle, version)
                .map_err(|e| e.to_string())?;
            snapshot.write(&path).map_err(|e| e.to_string())
        }
        Some("update-manifest") => noko_formal_harness::manifest::update_manifest(&root),
        Some("verify-manifest") => noko_formal_harness::manifest::verify_manifest(&root),
        Some("storediff") => {
            let mut store = None;
            let mut oracle = PathBuf::from("formal/.lake/build/bin/noko-oracle");
            while let Some(arg) = args.next() {
                match arg.as_str() {
                    "--store" if store.is_none() => {
                        store = Some(args.next().ok_or("missing store")?);
                    }
                    "--oracle" => oracle = args.next().ok_or("missing oracle path")?.into(),
                    _ => return Err(format!("unknown argument {arg}")),
                }
            }
            let store = store.ok_or("supply --store <name>")?;
            if oracle.is_relative() {
                oracle = root.join(oracle);
            }
            noko_formal_harness::storediff::catalog::generate(&root, &oracle, &store)
        }
        Some("generate") => {
            let mut modules = Vec::new();
            let mut all = false;
            let mut store = None;
            let mut oracle = PathBuf::from("formal/.lake/build/bin/noko-oracle");
            while let Some(arg) = args.next() {
                match arg.as_str() {
                    "--module" => modules.push(args.next().ok_or("missing module")?),
                    "--all" => all = true,
                    "--storediff" if store.is_none() => {
                        store = Some(args.next().ok_or("missing store")?);
                    }
                    "--oracle" => oracle = args.next().ok_or("missing oracle path")?.into(),
                    _ => return Err(format!("unknown argument {arg}")),
                }
            }
            if store.is_some() && (all || !modules.is_empty()) {
                return Err("--storediff cannot be combined with --all or --module".into());
            }
            if store.is_none() && all == !modules.is_empty() {
                return Err("supply --all or one or more --module values".into());
            }
            if oracle.is_relative() {
                oracle = root.join(oracle);
            }
            if let Some(store) = store {
                noko_formal_harness::storediff::catalog::generate(&root, &oracle, &store)
            } else {
                noko_formal_harness::generate::generate(&root, &oracle, &modules, all)
            }
        }
        _ => Err(
            "expected generate, storediff, coverage, update-registry, update-manifest, or verify-manifest".into(),
        ),
    }
}
fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}
