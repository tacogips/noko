#![forbid(unsafe_code)]

use std::collections::BTreeMap;
mod auth;
mod catalog;
mod execution;
pub use auth::stored_token;

/// Overrides that must never be supplied on the command line.
pub const FORBIDDEN_FLAGS: [&str; 19] = [
    "--redirect-uri",
    "--callback-url",
    "--identity-label",
    "--keychain-label",
    "--certificate",
    "--private-key",
    "--insecure",
    "--allow-insecure",
    "--trust-bypass",
    "--no-verify",
    "--mock-transport",
    "--fixture",
    "--fixtures",
    "--test-mode",
    "--base-url",
    "--api-host",
    "--token",
    "--access-token",
    "--client-secret",
];

/// Parsed invocation, independent of permission tiers.
#[derive(Debug, PartialEq, Eq)]
pub enum Command {
    Help,
    Version,
    Graphql {
        action: String,
        argument: Option<String>,
        options: BTreeMap<String, String>,
    },
    Auth {
        action: String,
    },
}

/// Parse arguments excluding the executable name.
pub fn parse(arguments: &[String]) -> Result<Command, String> {
    let mut positional = Vec::new();
    let mut options = BTreeMap::new();
    let mut index = 0;
    while index < arguments.len() {
        let arg = &arguments[index];
        if FORBIDDEN_FLAGS.iter().any(|flag| {
            arg == flag
                || arg
                    .strip_prefix(flag)
                    .is_some_and(|rest| rest.starts_with('='))
        }) {
            return Err(
                "Credential, host, certificate, and test overrides are not supported.".into(),
            );
        }
        if arg == "--help" || arg == "-h" {
            return Ok(Command::Help);
        }
        if arg == "--version" {
            return Ok(Command::Version);
        }
        if arg == "--pretty" || arg == "--include-referenced-types" {
            if options.insert(arg.clone(), String::new()).is_some() {
                return Err(format!("Duplicate option: {arg}"));
            }
        } else if [
            "--variables",
            "--variables-file",
            "--kinds",
            "--limit",
            "--select",
        ]
        .contains(&arg.as_str())
        {
            index += 1;
            let value = arguments
                .get(index)
                .filter(|value| !value.starts_with("--"))
                .ok_or_else(|| format!("Missing value for {arg}"))?;
            if options.insert(arg.clone(), value.clone()).is_some() {
                return Err(format!("Duplicate option: {arg}"));
            }
        } else if arg.starts_with('-') && arg != "-" {
            return Err(format!("Unknown option: {arg}"));
        } else {
            positional.push(arg.clone());
        }
        index += 1;
    }
    if positional.is_empty() {
        return Ok(Command::Help);
    }
    match positional.as_slice() {
        [group, action]
            if group == "auth"
                && ["oauth2", "status", "logout"].contains(&action.as_str())
                && options.keys().all(|key| key == "--pretty") =>
        {
            Ok(Command::Auth {
                action: action.clone(),
            })
        }
        [group, action, rest @ ..] if group == "graphql" => {
            let (count, allowed): (usize, &[&str]) = match action.as_str() {
                "query" => (1, &["--pretty", "--variables"]),
                "query-file" => (1, &["--pretty", "--variables-file"]),
                "schema" => (0, &["--pretty", "--include-referenced-types"]),
                "search" => (
                    1,
                    &[
                        "--pretty",
                        "--kinds",
                        "--limit",
                        "--include-referenced-types",
                    ],
                ),
                "operation" => (
                    1,
                    &["--pretty", "--variables", "--variables-file", "--select"],
                ),
                _ => return Err("Unknown graphql subcommand.".into()),
            };
            if rest.len() != count
                || options.keys().any(|key| !allowed.contains(&key.as_str()))
                || (options.contains_key("--variables") && options.contains_key("--variables-file"))
            {
                return Err("Invalid arguments for graphql command.".into());
            }
            if options.get("--limit").is_some_and(|value| {
                value
                    .parse::<usize>()
                    .ok()
                    .filter(|limit| *limit > 0)
                    .is_none()
            }) {
                return Err("Limit must be a positive integer.".into());
            }
            Ok(Command::Graphql {
                action: action.clone(),
                argument: rest.first().cloned(),
                options,
            })
        }
        _ => Err("Use graphql or auth with a supported subcommand.".into()),
    }
}

/// Execute a CLI invocation with tier-specific resolvers and explicit configuration.
pub fn run_with(
    tier: &str,
    arguments: &[String],
    metadata: &[serde_json::Value],
    schema: &str,
    resolvers: &noko_tool_kit::graphql::runtime::ResolverMap,
    env: &noko_tool_kit::EnvMap,
) -> i32 {
    run_with_opener(
        tier,
        arguments,
        metadata,
        schema,
        resolvers,
        env,
        &auth::SystemOpener,
    )
}
/// Execute with an injected browser opener.
pub fn run_with_opener(
    tier: &str,
    arguments: &[String],
    metadata: &[serde_json::Value],
    schema: &str,
    resolvers: &noko_tool_kit::graphql::runtime::ResolverMap,
    env: &noko_tool_kit::EnvMap,
    opener: &dyn noko_plugin_wrike_core::auth::oauth::Opener,
) -> i32 {
    let result: Result<i32, String> = (|| match parse(arguments)? {
        Command::Help => {
            println!(
                "Wrike {tier}\nUsage: graphql query|query-file|schema|search|operation; auth oauth2|status|logout"
            );
            Ok(0)
        }
        Command::Version => {
            println!("noko-wrike-{tier} {}", env!("CARGO_PKG_VERSION"));
            Ok(0)
        }
        Command::Auth { action } => auth::run(&action, env, opener),
        Command::Graphql {
            action,
            argument,
            options,
        } => match action.as_str() {
            "schema" => {
                print!("{schema}");
                Ok(0)
            }
            "search" => {
                let mut matches = search(argument.as_deref().unwrap_or(""), &options, metadata)?;
                if options.contains_key("--include-referenced-types") {
                    let catalog = catalog::parse(schema, tier)?;
                    let kinds = options
                        .get("--kinds")
                        .map(|s| {
                            s.split(',')
                                .map(|s| {
                                    if s.trim() == "query" {
                                        noko_tool_kit::DefinitionKind::Query
                                    } else {
                                        noko_tool_kit::DefinitionKind::Mutation
                                    }
                                })
                                .collect()
                        })
                        .unwrap_or_default();
                    let search_options = noko_tool_kit::search::SearchOptions {
                        kinds,
                        include_referenced_types: true,
                        limit: None,
                    };
                    let results = noko_tool_kit::search::search_schema(
                        &catalog,
                        argument.as_deref().unwrap_or(""),
                        &search_options,
                    )
                    .map_err(|_| "Invalid search expression")?;
                    for result in results.into_iter().filter(|r| r.reason.is_some()) {
                        matches.push(serde_json::json!({"name":result.name,"kind":format!("{:?}",result.kind),"reason":result.reason}));
                    }
                    if let Some(limit) =
                        options.get("--limit").and_then(|s| s.parse::<usize>().ok())
                    {
                        matches.truncate(limit);
                    }
                }
                let output = render_matches(matches, options.contains_key("--pretty"))
                    .map_err(|_| "Unable to serialize results")?;
                println!("{output}");
                Ok(0)
            }
            _ => execution::execute(
                &action,
                argument.as_deref().unwrap_or(""),
                &options,
                catalog::parse(schema, tier)?,
                resolvers,
            ),
        },
    })();
    match result {
        Ok(code) => code,
        Err(error) => {
            eprintln!("{error}");
            2
        }
    }
}
/// Compatibility entry point without credentials or resolvers.
pub fn run(tier: &str, arguments: &[String], metadata: &[serde_json::Value], schema: &str) -> i32 {
    run_with(
        tier,
        arguments,
        metadata,
        schema,
        &Default::default(),
        &Default::default(),
    )
}

/// Validate a document before any credentials or remote operations are accessed.
pub fn preflight(action: &str, document: &str) -> Result<(), String> {
    use std::io::Read;
    let text = if action == "query-file" {
        let file =
            std::fs::File::open(document).map_err(|_| "Unable to open query file.".to_owned())?;
        let mut bytes = Vec::new();
        file.take((noko_plugin_wrike_core::graphql::MAX_DOCUMENT_BYTES + 1) as u64)
            .read_to_end(&mut bytes)
            .map_err(|_| "Unable to read query file.".to_owned())?;
        String::from_utf8(bytes).map_err(|_| "Query file must be UTF-8.".to_owned())?
    } else {
        document.to_owned()
    };
    noko_plugin_wrike_core::graphql::parse(&text)
        .map(|_| ())
        .map_err(|_| "Invalid GraphQL document.".to_owned())
}

/// Search the available tier's root operations without accessing credentials or the network.
pub fn search(
    pattern: &str,
    options: &BTreeMap<String, String>,
    metadata: &[serde_json::Value],
) -> Result<Vec<serde_json::Value>, String> {
    let regex = regex::Regex::new(pattern).map_err(|_| "Invalid search expression.".to_owned())?;
    let kinds = options
        .get("--kinds")
        .map(|value| value.split(',').map(str::trim).collect::<Vec<_>>());
    if kinds.as_ref().is_some_and(|values| {
        values
            .iter()
            .any(|value| !["query", "mutation"].contains(value))
    }) {
        return Err("Only query and mutation search is available.".into());
    }
    let limit = options
        .get("--limit")
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or(usize::MAX);
    Ok(metadata
        .iter()
        .filter(|item| {
            let Some(field) = item.get("field").and_then(serde_json::Value::as_str) else {
                return false;
            };
            let kind = if item
                .get("operationClass")
                .and_then(serde_json::Value::as_str)
                == Some("read")
            {
                "query"
            } else {
                "mutation"
            };
            regex.is_match(field) && kinds.as_ref().is_none_or(|values| values.contains(&kind))
        })
        .take(limit)
        .cloned()
        .collect())
}

/// Render search results with sorted keys.
fn render_matches(
    mut matches: Vec<serde_json::Value>,
    pretty: bool,
) -> Result<String, serde_json::Error> {
    for value in &mut matches {
        value.sort_all_objects();
    }
    if pretty {
        serde_json::to_string_pretty(&matches)
    } else {
        serde_json::to_string(&matches)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn search_results_are_rendered_with_sorted_keys() {
        let matches = || vec![serde_json::json!({"z":1,"a":{"y":2,"b":3}})];
        assert_eq!(
            render_matches(matches(), false).unwrap(),
            r#"[{"a":{"b":3,"y":2},"z":1}]"#
        );
        assert_eq!(
            render_matches(matches(), true).unwrap(),
            "[\n  {\n    \"a\": {\n      \"b\": 3,\n      \"y\": 2\n    },\n    \"z\": 1\n  }\n]"
        );
    }
    #[test]
    fn preflight_validates_queries_and_bounds_files() {
        assert!(preflight("query", "{ tasks { id } }").is_ok());
        assert!(preflight("query", "{").is_err());
        let file = tempfile::NamedTempFile::new().expect("temporary file");
        std::fs::write(
            file.path(),
            " ".repeat(noko_plugin_wrike_core::graphql::MAX_DOCUMENT_BYTES + 1),
        )
        .expect("write fixture");
        assert!(preflight("query-file", file.path().to_str().expect("utf8 path")).is_err());
    }
    #[test]
    fn searches_only_supplied_metadata_and_selected_kind() {
        let metadata = vec![
            serde_json::json!({"field":"tasks", "operationClass":"read"}),
            serde_json::json!({"field":"updateTask", "operationClass":"write"}),
        ];
        let options = BTreeMap::from([("--kinds".to_owned(), "query".to_owned())]);
        let matches = search("(?i)task", &options, &metadata).expect("valid search");
        assert_eq!(matches.len(), 1);
        assert_eq!(matches[0]["field"], "tasks");
        assert!(search("[", &options, &metadata).is_err());
    }
    #[test]
    fn rejects_forbidden_overrides_even_with_values() {
        for flag in FORBIDDEN_FLAGS {
            assert!(parse(&[format!("{flag}=secret")]).is_err());
        }
    }
    #[test]
    fn parses_and_validates_commands() {
        let args = |items: &[&str]| {
            items
                .iter()
                .map(|item| (*item).to_owned())
                .collect::<Vec<_>>()
        };
        assert!(matches!(
            parse(&args(&["graphql", "query", "{ tasks { id } }"])),
            Ok(Command::Graphql { .. })
        ));
        assert!(
            parse(&args(&[
                "graphql",
                "operation",
                "tasks",
                "--variables",
                "{}",
                "--variables-file",
                "v.json"
            ]))
            .is_err()
        );
        assert!(parse(&args(&["graphql", "search", "task", "--limit", "0"])).is_err());
        assert!(matches!(
            parse(&args(&["auth", "status"])),
            Ok(Command::Auth { .. })
        ));
    }
}
