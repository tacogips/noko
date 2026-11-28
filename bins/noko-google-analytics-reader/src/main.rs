#![forbid(unsafe_code)]
use noko_plugin_ganalytics_core::{secret::SecretValue, tiers::Tier};
use noko_plugin_ganalytics_read::{
    account::{AccountResolver, DataSharingResolver},
    catalog::account_catalog,
};
use noko_tool_kit::{EnvMap, catalog::OperationKind, graphql::ResolverMap};
use std::sync::Arc;

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let env: EnvMap = std::env::vars().collect();
    let (status, output) = noko_plugin_ganalytics_cli::run(
        &args,
        &env,
        account_catalog(),
        Tier::Reader,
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
