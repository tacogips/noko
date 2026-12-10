#![forbid(unsafe_code)]
use noko_plugin_ganalytics_admin::{admin_catalog, register_admin_resolvers};
use noko_plugin_ganalytics_core::{secret::SecretValue, tiers::Tier};
use noko_plugin_ganalytics_read::{
    account::{AccountResolver, DataSharingResolver},
    gtm_special,
    lists::register_list_resolvers,
    reports::register_report_resolvers,
    singles::register_single_resolvers,
    unsupported::register_unsupported_resolvers,
};
use noko_plugin_ganalytics_write::register_writer_resolvers;
use noko_tool_kit::{EnvMap, catalog::OperationKind, graphql::ResolverMap};
use std::sync::Arc;

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let env: EnvMap = std::env::vars().collect();
    let (status, output) = noko_plugin_ganalytics_cli::run(
        &args,
        &env,
        admin_catalog(),
        Tier::Admin,
        env!("CARGO_PKG_VERSION"),
        |token| {
            let mut resolvers = ResolverMap::new();
            resolvers.insert(
                (OperationKind::Query, "gaAccount".into()),
                Arc::new(AccountResolver {
                    token: SecretValue::new(token.into()),
                    cancel: tokio_util::sync::CancellationToken::new(),
                }),
            );
            resolvers.insert(
                (OperationKind::Query, "gaDataSharingSettings".into()),
                Arc::new(DataSharingResolver {
                    token: SecretValue::new(token.into()),
                    cancel: tokio_util::sync::CancellationToken::new(),
                }),
            );
            register_report_resolvers(
                &mut resolvers,
                SecretValue::new(token.into()),
                tokio_util::sync::CancellationToken::new(),
            );
            register_single_resolvers(
                &mut resolvers,
                SecretValue::new(token.into()),
                tokio_util::sync::CancellationToken::new(),
            );
            register_list_resolvers(
                &mut resolvers,
                SecretValue::new(token.into()),
                tokio_util::sync::CancellationToken::new(),
            );
            gtm_special::register(
                &mut resolvers,
                SecretValue::new(token.into()),
                tokio_util::sync::CancellationToken::new(),
            );
            register_unsupported_resolvers(&mut resolvers);
            register_writer_resolvers(
                &mut resolvers,
                SecretValue::new(token.into()),
                tokio_util::sync::CancellationToken::new(),
            );
            register_admin_resolvers(
                &mut resolvers,
                SecretValue::new(token.into()),
                tokio_util::sync::CancellationToken::new(),
            );
            resolvers
        },
    )
    .await;
    if status == 0 {
        println!("{output}");
    } else {
        eprintln!("{output}");
    }
    std::process::exit(status);
}
