#![forbid(unsafe_code)]
//! Tier-neutral local CLI preparation.
use noko_plugin_ganalytics_core::{
    preflight::{PreparedGraphql, prepare},
    scopes::ScopeRequirement,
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
    if args.windows(2).any(|pair| {
        matches!(pair[0].as_str(), "--variables" | "--variables-file") && pair[1].starts_with("--")
    }) {
        return Err("Option requires a value.".into());
    }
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
    let (status, output) = run_inner(args, env, catalog, tier, version, make_resolvers).await;
    match scrub_output(&output, env) {
        Ok(output) => (status, output),
        Err(_) => (2, "Unable to safely redact output.".into()),
    }
}

fn scrub_output(
    output: &str,
    env: &noko_tool_kit::EnvMap,
) -> Result<String, noko_redact::RedactionFailure> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    for (key, value) in env {
        if (key.contains("GOOGLE") || key.contains("ANALYTICS"))
            && (key.ends_with("_TOKEN") || key.ends_with("_SECRET"))
        {
            redactor.register_exact_secret(value);
        }
    }
    if serde_json::from_str::<Value>(output).is_ok() {
        redactor.scrub_json_response(output)
    } else {
        redactor.scrub_response(output)
    }
}

async fn run_inner<F>(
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
            // The caller must supply the scopes associated with the supplied token.
            // A missing scope list is not evidence that any permission was granted.
            let granted: Vec<String> = env
                .get("NOKO_GOOGLE_ANALYTICS_GRANTED_SCOPES")
                .map(|value| value.split_whitespace().map(str::to_owned).collect())
                .unwrap_or_default();
            // The shared Google auth SDK defines the complete grant for each tier.
            // Requiring that grant avoids guessing individual provider operation scopes.
            let role = match tier {
                Tier::Reader => noko_google_auth::product::GoogleRole::Reader,
                Tier::Writer => noko_google_auth::product::GoogleRole::Writer,
                Tier::Admin => noko_google_auth::product::GoogleRole::Admin,
            };
            let allowed = ScopeRequirement::AnalyticsReadonly.is_satisfied(&granted)
                && noko_google_auth::product::scopes_for(GoogleProduct::Analytics, role, None)
                    .is_some_and(|required| required.iter().all(|scope| granted.contains(scope)));
            if !allowed {
                return (
                    3,
                    "Analytics granted scope metadata does not authorize the operation.".into(),
                );
            }
            let runtime = match noko_tool_kit::graphql::Runtime::new(
                catalog.clone(),
                catalog,
                make_resolvers(token),
            ) {
                Ok(runtime) => runtime,
                Err(_) => return (70, "Unable to initialize the operation catalog.".into()),
            };
            let mut result = runtime.execute(&source, prepared.variables()).await;
            if let Some(data) = &mut result.data {
                data.sort_all_objects();
            }
            let status = result.exit_code;
            match serde_json::to_string(&result) {
                Ok(output) => (status, output),
                Err(_) => (70, "Unable to serialize the result.".into()),
            }
        }
    }
}

#[cfg(test)]
mod redaction_tests {
    proptest::proptest! {
        #[test]
        fn repeated_credentials_are_removed(secret in "[a-z]{3,10}") {
            let mut env = noko_tool_kit::EnvMap::new();
            env.insert("NOKO_GOOGLE_ANALYTICS_ACCESS_TOKEN".into(), secret.clone());
            let overlapping = format!("{secret}x");
            env.insert("NOKO_GOOGLE_ANALYTICS_CLIENT_SECRET".into(), overlapping.clone());
            let input = format!("before:{overlapping}{secret}{secret}:after");
            let output = super::scrub_output(&input, &env).expect("safe output");
            proptest::prop_assert!(!output.contains(&secret));
            proptest::prop_assert!(!output.contains(&overlapping));
            proptest::prop_assert!(output.contains("[REDACTED]"));

            for scalar in ["null", "0", "1"] {
                let mut env = noko_tool_kit::EnvMap::new();
                env.insert("NOKO_GOOGLE_ANALYTICS_ACCESS_TOKEN".into(), scalar.into());
                let input = serde_json::json!({"value": format!("before {scalar}{scalar} after")}).to_string();
                let output = super::scrub_output(&input, &env).expect("safe scalar string");
                proptest::prop_assert!(!output.contains(scalar));
                let bare = format!(r#"{{"value":{scalar}}}"#);
                proptest::prop_assert!(super::scrub_output(&bare, &env).is_err());
            }
        }
    }
}

#[cfg(test)]
mod output_order_tests {
    use super::*;
    use noko_tool_kit::{
        catalog::{Operation, OperationKind, TypeRef},
        graphql::{Resolver, ResolverFuture, ResolverMap},
    };
    use std::sync::Arc;

    struct UnsortedResolver;

    impl Resolver for UnsortedResolver {
        fn resolve(&self, _: Map<String, Value>) -> ResolverFuture<'_> {
            Box::pin(async { Ok(serde_json::from_str(r#"{"z":1,"a":{"z":2,"a":3}}"#).unwrap()) })
        }
    }

    #[tokio::test]
    async fn response_data_uses_feature_off_key_order() {
        let catalog = Catalog {
            provider: "analytics".into(),
            tier: "writer".into(),
            types: vec![],
            operations: vec![Operation {
                name: "gaCreateProperty".into(),
                kind: OperationKind::Mutation,
                description: None,
                args: vec![],
                result_type: Some(TypeRef::Named("String".into())),
            }],
        };
        let mut env = noko_tool_kit::EnvMap::new();
        env.insert(
            "NOKO_GOOGLE_ANALYTICS_ACCESS_TOKEN".into(),
            "synthetic-token".into(),
        );
        let scopes = noko_google_auth::product::scopes_for(
            noko_google_auth::product::GoogleProduct::Analytics,
            noko_google_auth::product::GoogleRole::Writer,
            None,
        )
        .unwrap();
        env.insert(
            "NOKO_GOOGLE_ANALYTICS_GRANTED_SCOPES".into(),
            scopes.join(" "),
        );
        let args = vec![
            "graphql".into(),
            "query".into(),
            "mutation { gaCreateProperty }".into(),
        ];
        let (status, output) = run(&args, &env, catalog, Tier::Writer, "1.0", |_| {
            let mut resolvers = ResolverMap::new();
            resolvers.insert(
                (OperationKind::Mutation, "gaCreateProperty".into()),
                Arc::new(UnsortedResolver),
            );
            resolvers
        })
        .await;
        assert_eq!(status, 0, "{output}");
        assert!(
            output.contains(r#""data":{"gaCreateProperty":{"a":{"a":3,"z":2},"z":1}}"#),
            "{output}"
        );
    }
}
