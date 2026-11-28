#![forbid(unsafe_code)]

struct Handler;
impl noko_plugin_gservice_cli::TierHandler for Handler {
    fn handle<'a>(
        &'a self,
        args: &'a [String],
        env: &'a noko_tool_kit::EnvMap,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<String, String>> + 'a>> {
        Box::pin(async move {
            use noko_plugin_gservice_admin::{BillingPlan, http::BillingHttpClient};
            use noko_plugin_gservice_cli::{
                access_token, check_allowed, parse_flags, required, serde_json,
            };
            let index = args
                .iter()
                .position(|arg| arg.starts_with("--"))
                .unwrap_or(args.len());
            let flags = parse_flags(&args[index..])?;
            let words: Vec<&str> = args[..index].iter().map(String::as_str).collect();
            let key = env
                .get("NOKO_GOOGLE_SERVICE_BILLING_PLAN_KEY")
                .filter(|v| v.len() >= 32)
                .ok_or("Billing plan key is required")?;
            let now = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_err(|_| "Clock unavailable")?
                .as_secs();
            let cancel = tokio_util::sync::CancellationToken::new();
            let client = BillingHttpClient::new();
            match words.as_slice() {
                [
                    "billing",
                    "projects",
                    direction @ ("link" | "unlink"),
                    "plan",
                ] => {
                    check_allowed(&flags, &["--project", "--billing-account", "--ttl"])?;
                    let project = required(&flags, "--project")?;
                    let account = if *direction == "link" {
                        required(&flags, "--billing-account")?
                    } else if flags.contains_key("--billing-account") {
                        return Err("Unexpected billing account".into());
                    } else {
                        ""
                    };
                    let ttl = required(&flags, "--ttl")?
                        .parse::<u64>()
                        .map_err(|_| "Invalid plan TTL")?;
                    if !(60..=3600).contains(&ttl) {
                        return Err("Invalid plan TTL".into());
                    }
                    let credential =
                        access_token(env, noko_plugin_gservice_cli::Tier::Admin).await?;
                    let token = credential.expose_secret();
                    let plan = client
                        .plan(
                            project,
                            account,
                            noko_plugin_gservice_admin::http::PlanWindow { now, ttl },
                            key.as_bytes(),
                            token,
                            &cancel,
                        )
                        .await
                        .map_err(|_| "Billing plan failed")?;
                    serde_json::to_string(&plan).map_err(|_| "Billing plan failed".to_owned())
                }
                [
                    "billing",
                    "projects",
                    direction @ ("link" | "unlink"),
                    "apply",
                ] => {
                    check_allowed(&flags, &["--plan-json"])?;
                    let plan: BillingPlan = serde_json::from_str(required(&flags, "--plan-json")?)
                        .map_err(|_| "Invalid billing plan")?;
                    if (*direction == "unlink") != plan.billing_account.is_empty() {
                        return Err("Billing plan action mismatch".into());
                    }
                    let replay = env
                        .get("NOKO_GOOGLE_SERVICE_BILLING_REPLAY_DIR")
                        .map(std::path::Path::new)
                        .filter(|p| p.is_absolute())
                        .ok_or("Billing replay directory is required")?;
                    let credential =
                        access_token(env, noko_plugin_gservice_cli::Tier::Admin).await?;
                    let token = credential.expose_secret();
                    client
                        .apply(&plan, key.as_bytes(), now, replay, token, &cancel)
                        .await
                        .map_err(|_| "Billing apply failed")?;
                    Ok("{}".into())
                }
                _ => Err("Command is not yet available".into()),
            }
        })
    }
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let env = std::env::vars().collect();
    let result = noko_plugin_gservice_cli::run_with_env(
        &args,
        &env,
        noko_plugin_gservice_cli::Tier::Admin,
        &Handler,
    )
    .await;
    print!("{}", String::from_utf8_lossy(&result.stdout));
    eprint!("{}", String::from_utf8_lossy(&result.stderr));
    if result.exit_code != 0 {
        std::process::exit(result.exit_code);
    }
}
