#![forbid(unsafe_code)]
//! Tier-neutral local CLI preparation.
use noko_plugin_ganalytics_core::{
    preflight::{PreparedGraphql, prepare},
    tiers::Tier,
};
use noko_tool_kit::catalog::Catalog;
use serde_json::{Map, Value};
use std::io::Read;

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

#[derive(Debug)]
pub enum Command {
    Help,
    Version,
    Schema,
    Query {
        source: String,
        prepared: PreparedGraphql,
    },
}

fn read_once(path: &str) -> Result<String, String> {
    let file = std::fs::File::open(path).map_err(|_| "Could not open request file.")?;
    let mut data = Vec::new();
    file.take(65_537)
        .read_to_end(&mut data)
        .map_err(|_| "Could not read request file.")?;
    if data.len() > 65_536 {
        return Err("Request file is too large.".into());
    }
    String::from_utf8(data).map_err(|_| "Request file must be UTF-8.".into())
}

/// Prepare a supported command before any credential bootstrap.
pub fn prepare_command(args: &[String], catalog: &Catalog, tier: Tier) -> Result<Command, String> {
    for arg in args {
        let flag = arg.split('=').next().unwrap_or(arg);
        if FORBIDDEN_FLAGS.contains(&flag) {
            return Err(format!("The {flag} option is not supported."));
        }
    }
    if args.is_empty() || args.iter().any(|arg| arg == "--help" || arg == "-h") {
        return Ok(Command::Help);
    }
    if args.iter().any(|arg| arg == "--version") {
        return Ok(Command::Version);
    }
    if args == ["graphql", "schema"] {
        return Ok(Command::Schema);
    }
    let (source, variable_text) = match args {
        [group, op, doc] if group == "graphql" && op == "query" => (doc.clone(), None),
        [group, op, doc, flag, vars]
            if group == "graphql" && op == "query" && flag == "--variables" =>
        {
            (doc.clone(), Some(vars.clone()))
        }
        [group, op, path] if group == "graphql" && op == "query-file" => (read_once(path)?, None),
        [group, op, path, flag, vars]
            if group == "graphql" && op == "query-file" && flag == "--variables-file" =>
        {
            (read_once(path)?, Some(read_once(vars)?))
        }
        _ => return Err("Unknown command or invalid options.".into()),
    };
    let vars: Map<String, Value> = match variable_text {
        Some(text) => {
            serde_json::from_str(&text).map_err(|_| "Variables must be a JSON object.")?
        }
        None => Map::new(),
    };
    let prepared = prepare(&source, vars, catalog, tier).map_err(|error| error.message)?;
    Ok(Command::Query { source, prepared })
}

/// Run the locally supported command set with a caller-supplied tier catalog and resolver.
pub async fn run<F>(
    args: &[String],
    env: &noko_tool_kit::EnvMap,
    catalog: Catalog,
    tier: Tier,
    version: &str,
    make_resolvers: F,
) -> (i32, String)
where
    F: FnOnce(&str) -> noko_tool_kit::graphql::ResolverMap,
{
    let command = match prepare_command(args, &catalog, tier) {
        Ok(command) => command,
        Err(message) => return (2, message),
    };
    match command {
        Command::Help => (
            0,
            "Usage: graphql query <document> | query-file <path> | schema".into(),
        ),
        Command::Version => (0, version.into()),
        Command::Schema => (0, catalog.sdl()),
        Command::Query { source, prepared } => {
            use noko_google_auth::{
                env::{ExternalSource, explicit_credential},
                product::GoogleProduct,
            };
            let token = match explicit_credential(env, GoogleProduct::Analytics, None) {
                Ok(Some((ExternalSource::AccessToken, token))) if !token.is_empty() => token,
                _ => return (3, "An Analytics access token is required.".into()),
            };
            let runtime = match noko_tool_kit::graphql::Runtime::new(
                catalog.clone(),
                catalog,
                make_resolvers(token),
            ) {
                Ok(runtime) => runtime,
                Err(_) => return (70, "Unable to initialize the operation catalog.".into()),
            };
            let result = runtime.execute(&source, prepared.variables()).await;
            let status = result.exit_code;
            match serde_json::to_string(&result) {
                Ok(output) => (status, output),
                Err(_) => (70, "Unable to serialize the result.".into()),
            }
        }
    }
}
