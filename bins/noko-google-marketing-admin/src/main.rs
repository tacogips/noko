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
            if args.len() < 3 {
                return Err("Unknown admin command".into());
            }
            let action = parse_action(&args[2])?;
            let flags = parse_flags(&args[3..])?;
            if args[0] == "customers" && args[1] == "create-client" {
                check_allowed(
                    &flags,
                    &[
                        "--manager-customer-id",
                        "--name",
                        "--currency-code",
                        "--time-zone",
                        "--confirm-manager-customer-id",
                    ],
                )?;
                let input = noko_plugin_gmarketing_admin::client::CustomerClient {
                    manager: required(&flags, "--manager-customer-id")?,
                    descriptive_name: required(&flags, "--name")?,
                    currency_code: required(&flags, "--currency-code")?,
                    time_zone: required(&flags, "--time-zone")?,
                };
                return noko_plugin_gmarketing_admin::client::create_customer_client(
                    &ads_transport(env),
                    action,
                    &input,
                    flags
                        .get("--confirm-manager-customer-id")
                        .and_then(Option::as_deref),
                )
                .await
                .map(|mut v| {
                    v.sort_all_objects();
                    v.to_string()
                })
                .map_err(|e| e.to_string());
            }
            if args[0] == "manager-links" && args[1] == "link" {
                check_allowed(
                    &flags,
                    &[
                        "--manager-customer-id",
                        "--client-customer-id",
                        "--confirm-manager-customer-id",
                        "--confirm-client-customer-id",
                    ],
                )?;
                let manager = required(&flags, "--manager-customer-id")?;
                let client = required(&flags, "--client-customer-id")?;
                let executor = noko_plugin_gmarketing_admin::manager::ManagerLinkExecutor::new(
                    ads_transport(env),
                    manager.to_owned(),
                    client.to_owned(),
                )
                .map_err(|e| e.to_string())?;
                let mut progress = noko_plugin_gmarketing_admin::LinkProgress::default();
                noko_plugin_gmarketing_admin::execute::link(
                    &executor,
                    action,
                    manager,
                    client,
                    flags
                        .get("--confirm-manager-customer-id")
                        .and_then(Option::as_deref),
                    flags
                        .get("--confirm-client-customer-id")
                        .and_then(Option::as_deref),
                    &mut progress,
                )
                .await
                .map_err(|e| e.to_string())?;
                return Ok(format!(
                    "{{\"manager\":\"{manager}\",\"client\":\"{client}\",\"steps\":[\"invite\",\"lookup\",\"accept\"]}}"
                ));
            }
            Err("Unknown admin command".into())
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
        noko_plugin_gmarketing_core::MarketingMode::Admin,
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
    async fn link_plan_needs_no_credentials() {
        let args = [
            "manager-links",
            "link",
            "plan",
            "--manager-customer-id",
            "123",
            "--client-customer-id",
            "456",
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
