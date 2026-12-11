//! Check release documentation and documented command parsing.
use noko_release_units::{
    manifest::load_manifest,
    pxdocs::{PxDocsError, doc_bijection, extract_commands, leak_scan},
};
use std::{
    collections::BTreeSet,
    path::{Path, PathBuf},
    process::{Command, ExitCode},
};

fn main() -> ExitCode {
    match run(std::env::args_os().skip(1).collect()) {
        Ok(errors) if errors.is_empty() => ExitCode::SUCCESS,
        Ok(errors) => {
            for error in errors {
                eprintln!("{}:{}: {}", error.file.display(), error.line, error.message);
            }
            ExitCode::FAILURE
        }
        Err(message) => {
            eprintln!("noko-px-docs:1: {message}");
            ExitCode::FAILURE
        }
    }
}
fn run(args: Vec<std::ffi::OsString>) -> Result<Vec<PxDocsError>, String> {
    let mut root = None;
    let mut bin_dir = None;
    let mut home = None;
    let mut args = args.into_iter();
    while let Some(key) = args.next() {
        let value = args.next().ok_or("missing option value")?;
        match key.to_str() {
            Some("--root") if root.is_none() => root = Some(PathBuf::from(value)),
            Some("--bin-dir") if bin_dir.is_none() => bin_dir = Some(PathBuf::from(value)),
            Some("--home") if home.is_none() => home = Some(PathBuf::from(value)),
            _ => return Err("unknown or duplicate option".into()),
        }
    }
    let root = root.ok_or("missing --root")?;
    let bin_dir = bin_dir
        .ok_or("missing --bin-dir")?
        .canonicalize()
        .map_err(|e| e.to_string())?;
    let home = home
        .ok_or("missing --home")?
        .canonicalize()
        .map_err(|e| e.to_string())?;
    let path = home.join("pxdocs-empty-path");
    if !path.exists() {
        std::fs::create_dir(&path).map_err(|e| format!("cannot create empty PATH: {e}"))?;
    }
    let metadata = std::fs::symlink_metadata(&path).map_err(|e| e.to_string())?;
    if !metadata.file_type().is_dir()
        || std::fs::read_dir(&path)
            .map_err(|e| e.to_string())?
            .next()
            .is_some()
    {
        return Err("PATH directory must be empty and not a symlink".into());
    }
    let manifest_path = root.join("packaging/homebrew/units.toml");
    let manifest =
        load_manifest(&manifest_path).map_err(|e| format!("{}:1: {e}", manifest_path.display()))?;
    let binaries: BTreeSet<String> = manifest
        .units
        .iter()
        .flat_map(|unit| unit.binaries.iter().cloned())
        .collect();
    let docs = root.join("docs");
    let mut errors = doc_bijection(&manifest.units, &docs)
        .err()
        .unwrap_or_default();
    let mut files = Vec::new();
    collect_markdown(&docs, &mut files, &mut errors);
    for path in [root.join("README.md"), root.join("CONTRIBUTING.md")] {
        if path.is_file() {
            files.push(path);
        }
    }
    files.sort();
    for file in files {
        let text = match std::fs::read_to_string(&file) {
            Ok(text) => text,
            Err(error) => {
                errors.push(PxDocsError {
                    file,
                    line: 1,
                    message: error.to_string(),
                });
                continue;
            }
        };
        for line in leak_scan(&text) {
            errors.push(PxDocsError {
                file: file.clone(),
                line,
                message: "prohibited wording".into(),
            });
        }
        let (commands, extraction_errors) = extract_commands(&text, &file, &binaries);
        errors.extend(extraction_errors);
        for command in commands {
            let output = Command::new(bin_dir.join(&command.argv[0]))
                .args(&command.argv[1..])
                .arg("--help")
                .env_clear()
                .env("HOME", &home)
                .env("PATH", &path)
                .output();
            let failure = match output {
                Ok(output) => {
                    let stderr = String::from_utf8_lossy(&output.stderr).to_ascii_lowercase();
                    let stdout = String::from_utf8_lossy(&output.stdout).to_ascii_lowercase();
                    !output.status.success()
                        || stderr.contains("error:")
                        || stdout.contains("error:")
                        || stderr.contains("usage error")
                        || stdout.contains("usage error")
                }
                Err(_) => true,
            };
            if failure {
                errors.push(PxDocsError {
                    file: command.file,
                    line: command.line,
                    message: "documented command did not parse".into(),
                });
            }
        }
    }
    Ok(errors)
}
fn collect_markdown(dir: &Path, files: &mut Vec<PathBuf>, errors: &mut Vec<PxDocsError>) {
    match std::fs::read_dir(dir) {
        Ok(entries) => {
            for entry in entries {
                match entry {
                    Ok(entry) => match entry.file_type() {
                        Ok(kind) if kind.is_dir() => collect_markdown(&entry.path(), files, errors),
                        Ok(kind)
                            if kind.is_file()
                                && entry.path().extension().is_some_and(|ext| ext == "md") =>
                        {
                            files.push(entry.path())
                        }
                        Ok(_) => (),
                        Err(error) => errors.push(PxDocsError {
                            file: entry.path(),
                            line: 1,
                            message: error.to_string(),
                        }),
                    },
                    Err(error) => errors.push(PxDocsError {
                        file: dir.to_path_buf(),
                        line: 1,
                        message: error.to_string(),
                    }),
                }
            }
        }
        Err(error) => errors.push(PxDocsError {
            file: dir.to_path_buf(),
            line: 1,
            message: error.to_string(),
        }),
    }
}
