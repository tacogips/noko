use crate::AuditError;

/// Expand a command cell's literal alternatives; callers must resolve dynamic
/// subcommands from their declared action families before using the result.
pub(crate) fn command_cell(cell: &str) -> Result<Vec<String>, AuditError> {
    let command = cell
        .trim()
        .strip_prefix('`')
        .and_then(|s| s.strip_suffix('`'))
        .ok_or_else(|| AuditError("command cell must be one code span".into()))?;
    let mut paths = vec![String::new()];
    for word in command.split_whitespace() {
        if word.starts_with('<') || word.starts_with('[') || word.starts_with('-') {
            break;
        }
        let options: Vec<&str> = word.split("\\|").collect();
        if options
            .iter()
            .any(|v| v.is_empty() || !v.chars().all(|c| c.is_ascii_alphanumeric() || c == '-'))
        {
            return Err(AuditError("unsupported command alternative".into()));
        }
        paths = paths
            .into_iter()
            .flat_map(|path| {
                options.iter().map(move |part| {
                    if path.is_empty() {
                        (*part).to_owned()
                    } else {
                        format!("{path} {part}")
                    }
                })
            })
            .collect();
    }
    if paths.is_empty() || paths.iter().any(String::is_empty) {
        return Err(AuditError("empty command path".into()));
    }
    Ok(paths
        .into_iter()
        .map(|path| format!("cli:{path}"))
        .collect())
}
#[cfg(test)]
mod command_tests {
    use super::*;
    #[test]
    fn command_cells_expand_alternatives_and_reject_dynamic_tokens() {
        assert_eq!(
            command_cell("`workflow delete\\|activate\\|deactivate <workflow>`").unwrap(),
            [
                "cli:workflow delete",
                "cli:workflow activate",
                "cli:workflow deactivate"
            ]
        );
        assert!(command_cell("`workflow ${dynamic}`").is_err());
    }
}

/// Extract documented literal command rows, expanding aliases and declared
/// action lists. Rows containing flags rather than command names are ignored.
pub(crate) fn documented_commands(section: &str) -> Result<Vec<String>, AuditError> {
    let mut ids = Vec::new();
    for line in section.lines().filter(|line| line.starts_with("| `")) {
        let first_cell = line[1..]
            .split_inclusive('|')
            .scan(String::new(), |buffer, part| {
                buffer.push_str(part);
                if part.ends_with("\\|") {
                    Some(None)
                } else {
                    Some(Some(buffer.clone()))
                }
            })
            .flatten()
            .next()
            .ok_or_else(|| AuditError("malformed command table".into()))?;
        let mut spans = first_cell.split('`');
        let _prefix = spans.next();
        // A flag table can contain additional code spans for defaults. None of
        // those spans are commands, even if a default resembles a command.
        if spans
            .clone()
            .next()
            .is_some_and(|span| span.starts_with('-'))
        {
            continue;
        }
        while let Some(span) = spans.next() {
            if spans.next().is_none() {
                return Err(AuditError("unterminated command span".into()));
            }
            if span.starts_with('-') {
                continue;
            }
            if span.contains("<...>") {
                continue;
            }
            let mut parsed = command_cell(&format!("`{span}`"))?;
            if span.starts_with("workflow definition <action>") {
                let actions = line
                    .split_once("Actions: `")
                    .and_then(|(_, tail)| tail.split_once('`'))
                    .map(|(actions, _)| actions)
                    .ok_or_else(|| AuditError(format!("missing documented actions for {span}")))?;
                let prefixes = parsed;
                parsed = Vec::new();
                for prefix in prefixes {
                    for action in actions.split("\\|") {
                        if action.is_empty()
                            || !action.chars().all(|c| c.is_ascii_lowercase() || c == '-')
                        {
                            return Err(AuditError("invalid documented action".into()));
                        }
                        parsed.push(format!("{prefix} {action}"));
                    }
                }
            }
            ids.extend(parsed);
        }
    }
    if ids.is_empty() {
        return Err(AuditError("empty documented command inventory".into()));
    }
    ids.sort();
    ids.dedup();
    Ok(ids)
}
#[cfg(test)]
mod document_tests {
    use super::*;
    #[test]
    fn skips_entire_option_rows_including_defaults() {
        let section = "| `run <workflow>` | Run |\n| `--timeout <n>` (default `120000`), `--interval <n>` (default `1000`) | Options |\n";
        assert_eq!(documented_commands(section).expect("commands"), ["cli:run"]);
    }
    #[test]
    fn pinned_command_document_expands_aliases_and_actions() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../design-docs/specs/command.md");
        let text = std::fs::read_to_string(root).expect("command reference");
        let section = text
            .split_once("## 4.")
            .expect("section")
            .1
            .split_once("\n## 5.")
            .expect("next section")
            .0;
        let commands = documented_commands(section).expect("commands");
        assert!(
            !commands
                .iter()
                .any(|id| id == "cli:1000" || id == "cli:120000")
        );
        for id in [
            "cli:voice devices",
            "cli:doctor storage",
            "cli:workflow activate",
            "cli:events schedules inspect",
            "cli:workflow definition update-prompt",
        ] {
            assert!(commands.iter().any(|x| x == id), "missing {id}");
        }
    }
}

pub(crate) fn documented_units(section: &str) -> Result<Vec<String>, AuditError> {
    let table = section
        .split_once("| Unit (Archive Name) | Binaries in `bin/` | ")
        .ok_or_else(|| AuditError("missing release units table".into()))?
        .1;
    let mut ids = Vec::new();
    let mut units = 0;
    let mut binaries = 0;
    for line in table.lines().skip(2) {
        if !line.starts_with('|') {
            break;
        }
        let mut cells = line.split('|').skip(1);
        let unit = cells
            .next()
            .and_then(|cell| cell.trim().strip_prefix('`'))
            .and_then(|cell| cell.strip_suffix('`'))
            .ok_or_else(|| AuditError("invalid release unit".into()))?;
        let binary_cell = cells
            .next()
            .ok_or_else(|| AuditError("missing binary list".into()))?;
        ids.push(format!("unit:{unit}"));
        units += 1;
        let mut base = String::new();
        for (index, value) in binary_cell.split('`').enumerate() {
            if index % 2 == 0 {
                continue;
            }
            let name = if let Some(suffix) = value.strip_prefix('-') {
                if base.is_empty() {
                    return Err(AuditError(format!(
                        "abbreviated binary without base in {unit}"
                    )));
                }
                format!("{base}-{suffix}")
            } else if value.starts_with("noko") && !value.contains('/') {
                base = value.strip_suffix("-reader").unwrap_or(value).to_owned();
                value.to_owned()
            } else {
                continue;
            };
            let id = format!("binary:{name}");
            if ids.contains(&id) {
                return Err(AuditError(format!("duplicate binary {name}")));
            }
            ids.push(id);
            binaries += 1;
        }
    }
    if units != 25 || binaries != 61 {
        return Err(AuditError(format!(
            "release catalog incomplete: {units} units, {binaries} binaries"
        )));
    }
    Ok(ids)
}
#[cfg(test)]
mod unit_tests {
    use super::*;
    #[test]
    fn pinned_release_table_expands_abbreviated_binaries() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../design-docs/specs/command.md");
        let text = std::fs::read_to_string(path).expect("command spec");
        let section = text
            .split_once("## 5.")
            .expect("section")
            .1
            .split_once("\n## 6.")
            .expect("end")
            .0;
        let ids = documented_units(section).expect("units");
        for id in [
            "binary:noko-pdf",
            "binary:noko-pdf-reader",
            "unit:noko-google-documents",
            "binary:noko-google-docs-writer",
            "binary:noko-gmail-message-box",
            "binary:noko-meta-marketing-trusted-head-broker",
        ] {
            assert!(ids.iter().any(|value| value == id), "missing {id}");
        }
    }
}
