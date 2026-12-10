//! Conservative parsers for statically declared Swift CLI action enums.
use crate::AuditError;

pub(crate) fn enum_cases(source: &str, name: &str) -> Result<Vec<String>, AuditError> {
    let marker = format!("enum {name}:");
    let mut matches = source.match_indices(&marker);
    let start = matches
        .next()
        .ok_or_else(|| AuditError(format!("missing CLI enum {name}")))?
        .0;
    if matches.next().is_some() {
        return Err(AuditError(format!("duplicate CLI enum {name}")));
    }
    let tail = &source[start + marker.len()..];
    let body = tail
        .split_once('{')
        .ok_or_else(|| AuditError(format!("malformed CLI enum {name}")))?
        .1;
    let body = body
        .split_once('}')
        .ok_or_else(|| AuditError(format!("unterminated CLI enum {name}")))?
        .0;
    let mut cases = Vec::new();
    for line in body.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with("//") {
            continue;
        }
        if line.starts_with("static var allRawValues:") || line.starts_with("var roles:") {
            break;
        }
        let declaration = line
            .strip_prefix("case ")
            .ok_or_else(|| AuditError(format!("unsupported {name} enum declaration")))?;
        for entry in declaration.split(',') {
            let mut assignment = entry.trim().split('=');
            let identifier = assignment
                .next()
                .unwrap_or_default()
                .trim()
                .trim_matches('`');
            if identifier.is_empty()
                || !identifier
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || c == '_')
            {
                return Err(AuditError(format!("invalid {name} enum case")));
            }
            let value = if let Some(value) = assignment.next() {
                value
                    .trim()
                    .strip_prefix('"')
                    .and_then(|v| v.strip_suffix('"'))
                    .ok_or_else(|| AuditError(format!("nonliteral {name} enum case")))?
            } else {
                identifier
            };
            if assignment.next().is_some()
                || value.is_empty()
                || !value.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
            {
                return Err(AuditError(format!("invalid {name} enum raw value")));
            }
            if cases.iter().any(|v| v == value) {
                return Err(AuditError(format!("duplicate {name} enum value")));
            }
            cases.push(value.to_owned());
        }
    }
    if cases.is_empty() {
        return Err(AuditError(format!("empty CLI enum {name}")));
    }
    Ok(cases)
}
pub(crate) fn direct_family_actions(source: &str) -> Result<Vec<String>, AuditError> {
    let mappings = [
        ("session", "SessionClientSubcommand"),
        ("instance", "InstanceClientSubcommand"),
        ("setup", "SetupClientSubcommand"),
        ("graphql", "GraphQLClientAction"),
        ("model", "ModelClientAction"),
        ("provider", "ProviderClientAction"),
        ("routine", "RoutineClientAction"),
    ];
    let mut ids = Vec::new();
    for (route, name) in mappings {
        for action in enum_cases(source, name)? {
            ids.push(format!("cli:{route} {action}"));
        }
    }
    Ok(ids)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn parses_grouped_alias_and_escaped_cases() {
        let text =
            "enum Sample: String {\ncase one, two\ncase longName = \"long-name\"\ncase `import`\n}";
        assert_eq!(
            enum_cases(text, "Sample").expect("enum"),
            ["one", "two", "long-name", "import"]
        );
        assert!(enum_cases(&text.replace("\"long-name\"", "makeName()"), "Sample").is_err());
        assert!(enum_cases(&text.replace("case one, two", "case one, one"), "Sample").is_err());
    }
    #[test]
    fn pinned_family_actions_are_extracted() {
        let source = std::fs::read_to_string("/Users/taco/gits/tacogips/vemna/tmp/upstream/riela-53f3a229/Sources/RielaCLI/RielaClientFamilyArguments.swift").expect("pinned source");
        let actions = direct_family_actions(&source).expect("family actions");
        for id in [
            "cli:session continue",
            "cli:instance reload",
            "cli:graphql schema",
            "cli:provider refresh",
            "cli:routine set-overlap-policy",
        ] {
            assert!(actions.iter().any(|x| x == id), "missing {id}");
        }
    }
}

pub(crate) fn nested_family_actions(source: &str) -> Result<Vec<String>, AuditError> {
    let mut ids = Vec::new();
    for action in enum_cases(source, "WorkflowClientSubcommand")? {
        let children = match action.as_str() {
            "manifest" => Some("WorkflowManifestClientSubcommand"),
            "definition" => Some("WorkflowDefinitionClientSubcommand"),
            _ => None,
        };
        if let Some(children) = children {
            for child in enum_cases(source, children)? {
                ids.push(format!("cli:workflow {action} {child}"));
            }
        } else {
            ids.push(format!("cli:workflow {action}"));
        }
    }
    for action in enum_cases(source, "EventsClientAction")? {
        if action == "schedules" {
            for child in enum_cases(source, "EventSchedulesClientAction")? {
                ids.push(format!("cli:events schedules {child}"));
            }
        } else {
            ids.push(format!("cli:events {action}"));
        }
    }
    Ok(ids)
}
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
mod nested_tests {
    use super::*;
    #[test]
    fn nested_events_and_workflow_expand_from_source() {
        let source = std::fs::read_to_string("/Users/taco/gits/tacogips/vemna/tmp/upstream/riela-53f3a229/Sources/RielaCLI/RielaClientFamilyArguments.swift").expect("pinned source");
        let ids = nested_family_actions(&source).expect("nested actions");
        for id in [
            "cli:workflow manifest validate",
            "cli:workflow definition update-prompt",
            "cli:events schedules inspect",
        ] {
            assert!(ids.iter().any(|x| x == id));
        }
    }
    #[test]
    fn command_cells_expand_alternatives_and_reject_dynamic_tokens() {
        assert_eq!(
            command_cell("`workflow delete\\|activate\\|deactivate <workflow>`").expect("commands"),
            [
                "cli:workflow delete",
                "cli:workflow activate",
                "cli:workflow deactivate"
            ]
        );
        assert!(command_cell("`workflow ${dynamic}`").is_err());
    }
}

/// Resolve every registered router type to its literal command name.
pub(crate) fn router_names(source: &str) -> Result<Vec<String>, AuditError> {
    let list = source
        .split_once("subcommands: [")
        .ok_or_else(|| AuditError("missing router registrations".into()))?
        .1
        .split_once(']')
        .ok_or_else(|| AuditError("unterminated router registrations".into()))?
        .0;
    let mut names = Vec::new();
    for entry in list
        .split(',')
        .map(str::trim)
        .filter(|entry| !entry.is_empty())
    {
        let ty = entry
            .strip_suffix(".self")
            .ok_or_else(|| AuditError("unsupported router registration".into()))?;
        if ty.is_empty() || !ty.chars().all(|c| c.is_ascii_alphanumeric()) {
            return Err(AuditError("invalid router type".into()));
        }
        let marker = format!("struct {ty}:");
        let body = source
            .split_once(&marker)
            .ok_or_else(|| AuditError(format!("missing router type {ty}")))?
            .1;
        let body = body
            .split_once("\n}")
            .ok_or_else(|| AuditError(format!("unterminated router type {ty}")))?
            .0;
        let tail = if let Some((_, tail)) = body.split_once("passthroughRouteConfiguration(\"") {
            tail
        } else if let Some((_, tail)) = body.split_once("commandName: \"") {
            tail
        } else {
            return Err(AuditError(format!("unsupported configuration for {ty}")));
        };
        let value = tail
            .split_once('"')
            .ok_or_else(|| AuditError(format!("unterminated command name for {ty}")))?
            .0;
        if value.is_empty() || !value.chars().all(|c| c.is_ascii_lowercase() || c == '-') {
            return Err(AuditError(format!("invalid command name for {ty}")));
        }
        if names.iter().any(|existing| existing == value) {
            return Err(AuditError(format!("duplicate router command {value}")));
        }
        names.push(value.to_owned());
    }
    if names.is_empty() {
        return Err(AuditError("empty router registrations".into()));
    }
    Ok(names)
}
#[cfg(test)]
mod router_tests {
    use super::*;
    #[test]
    fn pinned_router_resolves_all_registrations() {
        let source = std::fs::read_to_string("/Users/taco/gits/tacogips/vemna/tmp/upstream/riela-53f3a229/Sources/RielaCLI/RielaClientCommandRouter.swift").expect("router source");
        let names = router_names(&source).expect("router names");
        assert_eq!(names.len(), 33);
        for name in ["voice", "events", "workflow", "version"] {
            assert!(names.iter().any(|entry| entry == name));
        }
        assert!(router_names(&source.replace("VoiceRoute.self", "UnknownRoute.self")).is_err());
    }
}

pub(crate) fn other_family_actions(
    root: &std::path::Path,
    families: &str,
) -> Result<Vec<String>, AuditError> {
    let mappings = [
        ("RielaCommand.swift", "package", "PackageCommandKind"),
        ("RielaCommand.swift", "node", "NodeCommandKind"),
        ("RielaCommand.swift", "specialist", "SpecialistCommandKind"),
        ("RielaCommand.swift", "loop", "LoopCommandKind"),
        ("RielaCommand.swift", "task", "TaskCommandKind"),
        ("MemoryCommandModels.swift", "memory", "MemoryCommandKind"),
        ("StorageRoots.swift", "storage", "StorageClientAction"),
        (
            "Remotes/RemoteCommands.swift",
            "remote",
            "RemoteClientAction",
        ),
        (
            "Ask/Surfaces/AskCommandArguments.swift",
            "ask",
            "AskClientAction",
        ),
    ];
    let mut ids = Vec::new();
    for (path, route, name) in mappings {
        let source = std::fs::read_to_string(root.join(path))
            .map_err(|e| AuditError(format!("{}: {e}", root.join(path).display())))?;
        for action in enum_cases(&source, name)? {
            ids.push(format!("cli:{route} {action}"));
        }
    }
    for (route, name) in [("hook", "HookClientVendor"), ("serve", "ServeClientAction")] {
        for action in enum_cases(families, name)? {
            ids.push(format!("cli:{route} {action}"));
        }
    }
    let pairing = std::fs::read_to_string(root.join("Pairing/PairingCommands.swift"))
        .map_err(|e| AuditError(e.to_string()))?;
    for action in enum_cases(&pairing, "ServePairingClientAction")? {
        ids.push(format!("cli:serve pairing {action}"));
    }
    for action in enum_cases(families, "BotClientAction")? {
        let target = match action.as_str() {
            "memory" => Some(("Bots/BotMemoryCommands.swift", "BotMemoryClientAction")),
            "job" => Some(("BotJobs/BotJobCommands.swift", "BotJobClientAction")),
            "suggestion" => Some(("BotJobs/BotJobCommands.swift", "BotSuggestionClientAction")),
            _ => None,
        };
        if let Some((path, name)) = target {
            let source =
                std::fs::read_to_string(root.join(path)).map_err(|e| AuditError(e.to_string()))?;
            for child in enum_cases(&source, name)? {
                ids.push(format!("cli:bot {action} {child}"));
            }
        } else {
            ids.push(format!("cli:bot {action}"));
        }
    }
    Ok(ids)
}
#[cfg(test)]
mod other_tests {
    use super::*;
    #[test]
    fn pinned_nested_bot_and_other_actions() {
        let root = std::path::Path::new(
            "/Users/taco/gits/tacogips/vemna/tmp/upstream/riela-53f3a229/Sources/RielaCLI",
        );
        let families = std::fs::read_to_string(root.join("RielaClientFamilyArguments.swift"))
            .expect("family source");
        let ids = other_family_actions(root, &families).expect("actions");
        for id in [
            "cli:bot memory show",
            "cli:bot suggestion list",
            "cli:serve pairing mint",
            "cli:remote list",
            "cli:hook codex",
        ] {
            assert!(ids.iter().any(|entry| entry == id), "missing {id}");
        }
    }
}

fn literal_array(source: &str, marker: &str) -> Result<Vec<String>, AuditError> {
    let body = source
        .split_once(marker)
        .ok_or_else(|| AuditError(format!("missing array {marker}")))?
        .1
        .split_once('[')
        .ok_or_else(|| AuditError("missing array start".into()))?
        .1
        .split_once(']')
        .ok_or_else(|| AuditError("missing array end".into()))?
        .0;
    let mut values = Vec::new();
    for value in body.split(',').map(str::trim).filter(|v| !v.is_empty()) {
        let value = value
            .strip_prefix('"')
            .and_then(|v| v.strip_suffix('"'))
            .ok_or_else(|| AuditError(format!("nonliteral array {marker}")))?;
        if value.is_empty()
            || !value.chars().all(|c| c.is_ascii_lowercase() || c == '-')
            || values.iter().any(|v| v == value)
        {
            return Err(AuditError(format!("invalid array {marker}")));
        }
        values.push(value.to_owned());
    }
    if values.is_empty() {
        return Err(AuditError(format!("empty array {marker}")));
    }
    Ok(values)
}
pub(crate) fn reconcile_router(router: &str, enumerator: &str) -> Result<Vec<String>, AuditError> {
    let routes = router_names(router)?;
    let leaves = literal_array(enumerator, "static let leafRoutes:")?;
    let expanded = literal_array(enumerator, "static let expandedRoutes:")?;
    for route in &routes {
        if usize::from(leaves.contains(route)) + usize::from(expanded.contains(route)) != 1 {
            return Err(AuditError(format!(
                "unclassified or duplicate router route: {route}"
            )));
        }
    }
    for route in leaves.iter().chain(&expanded) {
        if !routes.contains(route) {
            return Err(AuditError(format!("unknown enumerated route: {route}")));
        }
    }
    Ok(routes)
}
pub(crate) fn cache_gateway_actions(cache: &str, gateway: &str) -> Result<Vec<String>, AuditError> {
    let mut ids = literal_array(cache, "static let operations =")?
        .into_iter()
        .map(|name| format!("cli:cache {name}"))
        .collect::<Vec<_>>();
    ids.push("cli:gateway list".to_owned());
    ids.extend(
        enum_cases(gateway, "BuiltinGatewayCLI")?
            .into_iter()
            .map(|name| format!("cli:gateway {name}")),
    );
    Ok(ids)
}
#[cfg(test)]
mod coverage_tests {
    use super::*;
    #[test]
    fn pinned_router_enumerator_and_cache_gateway() {
        let root = std::path::Path::new(
            "/Users/taco/gits/tacogips/vemna/tmp/upstream/riela-53f3a229/Sources/RielaCLI",
        );
        let read = |name| std::fs::read_to_string(root.join(name)).expect("source");
        let router = read("RielaClientCommandRouter.swift");
        let enumerator = read("CLISurfaceEnumeration.swift");
        assert_eq!(
            reconcile_router(&router, &enumerator)
                .expect("coverage")
                .len(),
            33
        );
        assert!(reconcile_router(&router, &enumerator.replace("\"voice\",", "")).is_err());
        let actions =
            cache_gateway_actions(&read("CacheCommands.swift"), &read("GatewayCommand.swift"))
                .expect("actions");
        for id in [
            "cli:cache maintain",
            "cli:gateway list",
            "cli:gateway google-docs",
        ] {
            assert!(actions.iter().any(|entry| entry == id));
        }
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

pub(crate) fn manual_actions(
    families: &str,
    enumerator: &str,
    ask_tool: &str,
) -> Result<Vec<String>, AuditError> {
    let mut ids = literal_array(enumerator, "static let leafRoutes:")?
        .into_iter()
        .map(|name| format!("cli:{name}"))
        .collect::<Vec<_>>();
    for (route, name) in [
        ("auth", "PasskeyClientAction"),
        ("worker", "DistributedWorkerClientAction"),
        ("kaiba instance", "KaibaInstanceClientAction"),
    ] {
        for action in enum_cases(families, name)? {
            ids.push(format!("cli:{route} {action}"));
        }
    }
    for (marker, id) in [
        ("CLICommandDescriptor([\"worker\"])", "cli:worker"),
        (
            "CLICommandDescriptor([route, \"storage\"])",
            "cli:doctor storage",
        ),
        (
            "CLICommandDescriptor([route, \"handover\"])",
            "cli:session handover",
        ),
        (
            "return [CLICommandDescriptor([route])] + commandsBesideBareRoute(route)",
            "cli:ask",
        ),
        (
            "return [CLICommandDescriptor([route])] + commandsBesideBareRoute(route)",
            "cli:serve",
        ),
    ] {
        if !enumerator.contains(marker) {
            return Err(AuditError(format!("missing enumerator evidence for {id}")));
        }
        ids.push(id.to_owned());
    }
    let environment = enumerator
        .split_once("case \"environment\":")
        .and_then(|(_, tail)| tail.split_once("case \"voice\":"))
        .map(|(body, _)| body)
        .ok_or_else(|| AuditError("missing environment expansion".into()))?;
    for value in literal_array(environment, "return nested(")? {
        ids.push(format!("cli:environment {value}"));
    }
    let verb = ask_tool
        .split_once("static let verb = \"")
        .and_then(|(_, tail)| tail.split_once('"'))
        .map(|(value, _)| value)
        .ok_or_else(|| AuditError("missing Ask tool-server verb".into()))?;
    if !enumerator.contains("AskToolServerArguments.verb")
        || verb.is_empty()
        || !verb.chars().all(|c| c.is_ascii_lowercase() || c == '-')
    {
        return Err(AuditError("invalid Ask tool-server mapping".into()));
    }
    ids.push(format!("cli:ask {verb}"));
    Ok(ids)
}
#[cfg(test)]
mod manual_tests {
    use super::*;
    #[test]
    fn pinned_manual_dispatch_is_complete_and_requires_source_evidence() {
        let root = std::path::Path::new(
            "/Users/taco/gits/tacogips/vemna/tmp/upstream/riela-53f3a229/Sources/RielaCLI",
        );
        let read = |name| std::fs::read_to_string(root.join(name)).expect("source");
        let families = read("RielaClientFamilyArguments.swift");
        let enumerator = read("CLISurfaceEnumeration.swift");
        let ask = read("Ask/ToolServer/AskToolServer.swift");
        let ids = manual_actions(&families, &enumerator, &ask).expect("manual routes");
        for id in [
            "cli:auth invite",
            "cli:worker",
            "cli:worker status",
            "cli:kaiba instance list",
            "cli:environment reload",
            "cli:doctor storage",
            "cli:session handover",
            "cli:ask tool-server",
            "cli:serve",
            "cli:version",
        ] {
            assert!(ids.iter().any(|value| value == id), "missing {id}");
        }
        assert!(
            manual_actions(
                &families,
                &enumerator.replace("AskToolServerArguments.verb", "unknown"),
                &ask
            )
            .is_err()
        );
    }
}
