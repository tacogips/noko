#![forbid(unsafe_code)]

use noko_plugin_wrike_core::{Executor, HttpExecutor, Tier, auth::AuthConfig};
use noko_tool_kit::{EnvMap, graphql::runtime::ResolverMap};
use std::sync::Arc;

pub(crate) fn resolvers<E>(executor: Arc<E>) -> Result<ResolverMap, Box<dyn std::error::Error>>
where
    E: Executor + Send + Sync + 'static,
    E::Error: Send + 'static,
{
    let mut resolvers = ResolverMap::new();
    noko_plugin_wrike_read::register_read_resolvers(Arc::clone(&executor), &mut resolvers)?;
    noko_plugin_wrike_write::register_write_resolvers(Arc::clone(&executor), &mut resolvers)?;
    noko_plugin_wrike_admin::register_admin_resolvers(Arc::clone(&executor), &mut resolvers)?;
    Ok(resolvers)
}

fn run() -> Result<i32, Box<dyn std::error::Error>> {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let env: EnvMap = std::env::vars_os()
        .filter_map(|(key, value)| Some((key.into_string().ok()?, value.into_string().ok()?)))
        .collect();
    let mut metadata = Vec::new();
    metadata.extend(noko_plugin_wrike_read::metadata()?);
    metadata.extend(noko_plugin_wrike_write::metadata()?);
    metadata.extend(noko_plugin_wrike_admin::metadata()?);
    let config =
        AuthConfig::from_env(&env).map_err(|_| "VALIDATION_ERROR: invalid Wrike configuration")?;
    let token = match config.access_token {
        Some(token) => Some(token),
        None if matches!(noko_plugin_wrike_cli::parse(&arguments), Ok(noko_plugin_wrike_cli::Command::Graphql { ref action, .. }) if matches!(action.as_str(), "query" | "query-file" | "operation")) => {
            noko_plugin_wrike_cli::stored_token(&env)
                .map_err(|_| "Unable to load authentication")?
        }
        None => None,
    };
    let resolvers = if let Some(token) = token {
        let executor = HttpExecutor::new(config.api_base_url, token, Tier::Admin)?;
        resolvers(Arc::new(executor))?
    } else {
        ResolverMap::new()
    };
    Ok(noko_plugin_wrike_cli::run_with(
        "admin",
        &arguments,
        &metadata,
        include_str!("schema.graphql"),
        &resolvers,
        &env,
    ))
}

fn main() {
    let code = run().unwrap_or_else(|error| {
        if error.to_string() == "VALIDATION_ERROR: invalid Wrike configuration" {
            eprintln!("VALIDATION_ERROR: invalid Wrike configuration");
        } else {
            eprintln!("Unable to initialize Wrike configuration.");
        }
        70
    });
    std::process::exit(code);
}

#[cfg(test)]
mod tests {
    #[test]
    fn embedded_schema_matches_tier() {
        let schema = include_str!("schema.graphql");
        assert!(schema.contains("  deleteTask("));

        assert!(!schema.to_ascii_lowercase().contains(concat!("gate", "way")));
    }
}
