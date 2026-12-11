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
            if args.len() >= 3 && args[0] == "campaigns" && args[1] == "create" {
                let action = parse_action(&args[2])?;
                let flags = parse_flags(&args[3..])?;
                check_allowed(
                    &flags,
                    &[
                        "--customer-id",
                        "--name",
                        "--budget-micros",
                        "--confirm-customer-id",
                    ],
                )?;
                let customer = required(&flags, "--customer-id")?;
                let name = required(&flags, "--name")?;
                let budget_micros = required(&flags, "--budget-micros")?
                    .parse()
                    .map_err(|_| "Invalid budget")?;
                let confirmation = flags
                    .get("--confirm-customer-id")
                    .and_then(Option::as_deref);
                let input = noko_plugin_gmarketing_write::campaign::Campaign {
                    customer,
                    name,
                    budget_micros,
                };
                return noko_plugin_gmarketing_write::campaign::campaign(
                    &ads_transport(env),
                    action,
                    &input,
                    confirmation,
                )
                .await
                .map(|mut v| {
                    v.sort_all_objects();
                    v.to_string()
                })
                .map_err(|e| e.to_string());
            }
            if args.len() >= 4
                && args[0] == "admob"
                && args[1] == "adunits"
                && args[2] == "create-native"
            {
                let action = parse_action(&args[3])?;
                let flags = parse_flags(&args[4..])?;
                check_allowed(&flags, &["--account", "--app", "--name"])?;
                return noko_plugin_gmarketing_write::admob::native_ad_unit(
                    action,
                    required(&flags, "--account")?,
                    required(&flags, "--app")?,
                    required(&flags, "--name")?,
                )
                .map(|mut v| {
                    v.sort_all_objects();
                    v.to_string()
                })
                .map_err(|e| e.to_string());
            }
            Err("Unknown writer command".into())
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
        noko_plugin_gmarketing_core::MarketingMode::Writer,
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
    async fn campaign_plan_needs_no_credentials_and_apply_needs_confirmation() {
        let args = [
            "campaigns",
            "create",
            "plan",
            "--customer-id",
            "123",
            "--name",
            "test",
            "--budget-micros",
            "100",
        ]
        .map(str::to_owned);
        assert!(
            Handler
                .handle(&args, &noko_tool_kit::EnvMap::new())
                .await
                .is_ok()
        );
        let mut apply = args;
        apply[2] = "apply".into();
        assert!(
            Handler
                .handle(&apply, &noko_tool_kit::EnvMap::new())
                .await
                .is_err()
        );
    }
}
