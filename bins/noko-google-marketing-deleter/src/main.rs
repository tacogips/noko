#![forbid(unsafe_code)]

struct Handler;
impl noko_plugin_gmarketing_cli::TierHandler for Handler {
    fn handle<'a>(
        &'a self,
        args: &'a [String],
        env: &'a noko_tool_kit::EnvMap,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<String, String>> + 'a>> {
        Box::pin(async move {
            use noko_plugin_gmarketing_cli::{
                ads_transport, check_allowed, parse_action, parse_flags, required,
            };
            use noko_plugin_gmarketing_remove::mutation::{Collection, remove};
            if args.len() < 3 || args[0] != "remove" {
                return Err("Unknown deleter command".into());
            }
            let collection = match args[1].as_str() {
                "campaigns" => Collection::Campaigns,
                "campaign-budgets" => Collection::CampaignBudgets,
                "ad-groups" => Collection::AdGroups,
                "ad-group-ads" => Collection::AdGroupAds,
                "ad-group-criteria" => Collection::AdGroupCriteria,
                "campaign-criteria" => Collection::CampaignCriteria,
                _ => return Err("Unknown collection".into()),
            };
            let action = parse_action(&args[2])?;
            let flags = parse_flags(&args[3..])?;
            check_allowed(
                &flags,
                &[
                    "--customer-id",
                    "--resource-name",
                    "--confirm-customer-id",
                    "--confirm-resource-name",
                ],
            )?;
            remove(
                &ads_transport(env),
                action,
                collection,
                required(&flags, "--customer-id")?,
                required(&flags, "--resource-name")?,
                flags
                    .get("--confirm-customer-id")
                    .and_then(Option::as_deref),
                flags
                    .get("--confirm-resource-name")
                    .and_then(Option::as_deref),
            )
            .await
            .map(|mut v| {
                v.sort_all_objects();
                v.to_string()
            })
            .map_err(|e| e.to_string())
        })
    }
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let env = std::env::vars().collect();
    let result = noko_plugin_gmarketing_cli::run_with_env(
        &args,
        &env,
        noko_plugin_gmarketing_core::MarketingMode::Deleter,
        &Handler,
    )
    .await;
    print!("{}", String::from_utf8_lossy(&result.stdout));
    eprint!("{}", String::from_utf8_lossy(&result.stderr));
    if result.exit_code != 0 {
        std::process::exit(result.exit_code);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_plugin_gmarketing_cli::TierHandler;
    #[tokio::test]
    async fn removal_plan_needs_no_credentials() {
        let args = [
            "remove",
            "campaigns",
            "plan",
            "--customer-id",
            "123",
            "--resource-name",
            "customers/123/campaigns/1",
        ]
        .map(str::to_owned);
        assert!(
            Handler
                .handle(&args, &noko_tool_kit::EnvMap::new())
                .await
                .is_ok()
        );
    }
}
