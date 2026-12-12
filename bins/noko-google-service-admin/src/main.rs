#![forbid(unsafe_code)]

mod read;

fn scrub_plan(output: &str, token: &str, key: &str) -> Result<String, String> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    redactor.register_exact_secret(token);
    redactor.register_exact_secret(key);
    redactor
        .scrub_json_response(output)
        .map_err(|_| "Response redaction failed".to_owned())
}

struct Handler;
impl noko_plugin_gservice_cli::TierHandler for Handler {
    fn credentials(&self) -> Vec<&str> {
        vec![]
    }
    fn handle<'a>(
        &'a self,
        args: &'a [String],
        env: &'a noko_tool_kit::EnvMap,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<String, String>> + 'a>> {
        Box::pin(async move {
            if !matches!(args.first().map(String::as_str), Some("billing"))
                || !matches!(args.get(1).map(String::as_str), Some("projects"))
                || !matches!(args.get(2).map(String::as_str), Some("link" | "unlink"))
            {
                return noko_plugin_gservice_cli::TierHandler::handle(&read::Handler, args, env)
                    .await;
            }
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
                    let output = serde_json::to_string(&plan)
                        .map_err(|_| "Billing plan failed".to_owned())?;
                    scrub_plan(&output, token, key)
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

#[cfg(test)]
mod tests {
    use super::*;
    use noko_plugin_gservice_cli::{Tier, dispatch, http::Uri, run_with_env};
    use wiremock::{Mock, MockServer, ResponseTemplate};

    #[test]
    fn billing_plan_output_scrubs_resolved_credentials() {
        let output = r#"{"project":"fixture-token","signature":"fixture-plan-key"}"#;
        let clean = scrub_plan(output, "fixture-token", "fixture-plan-key").unwrap();
        assert!(!clean.contains("fixture-token"));
        assert!(!clean.contains("fixture-plan-key"));
        assert!(scrub_plan(output, "R", "fixture-plan-key").is_err());
    }

    #[test]
    fn billing_plan_scrubs_escaped_credential_without_reordering_fields() {
        let token = "fixture\nsecret";
        let plan = noko_plugin_gservice_admin::BillingPlan {
            plan_id: "id".into(),
            project: token.into(),
            billing_account: "account".into(),
            fingerprint: "fingerprint".into(),
            issued_at: 1,
            expires_at: 2,
            digest: "digest".into(),
            signature: "signature".into(),
        };
        let output = noko_plugin_gservice_cli::serde_json::to_string(&plan).unwrap();
        let clean = scrub_plan(&output, token, "fixture-key").unwrap();
        assert_eq!(
            clean,
            r#"{"plan_id":"id","project":"[REDACTED]","billing_account":"account","fingerprint":"fingerprint","issued_at":1,"expires_at":2,"digest":"digest","signature":"signature"}"#
        );
    }

    #[tokio::test]
    async fn every_admin_command_reaches_the_concrete_handler() {
        let commands = [
            "services list",
            "services get",
            "operations get",
            "iam permissions test",
            "api-keys list",
            "api-keys get",
            "billing accounts list",
            "billing accounts get",
            "billing projects get",
            "quotas limits list",
            "quotas usage list",
            "quotas overrides list",
            "billing projects link plan",
            "billing projects link apply",
            "billing projects unlink plan",
            "billing projects unlink apply",
        ];
        for command in commands {
            let args: Vec<String> = command.split_whitespace().map(str::to_owned).collect();
            let result = run_with_env(&args, &Default::default(), Tier::Admin, &Handler).await;
            let error = String::from_utf8_lossy(&result.stderr);
            assert_ne!(result.exit_code, 5, "{command}: {error}");
            assert!(!error.contains("not yet available"), "{command}: {error}");
        }
    }

    #[tokio::test]
    async fn every_admin_read_routes_and_dispatches_to_a_mock() {
        let commands = [
            "services list --project p",
            "services get --project p --service svc",
            "operations get --operation op",
            "iam permissions test --project p --permissions read",
            "api-keys list --project p",
            "api-keys get --project p --key key",
            "billing accounts list",
            "billing accounts get --account acct",
            "billing projects get --project p",
            "quotas limits list --project p --service svc",
            "quotas usage list --project p --service svc",
            "quotas overrides list --project p --service svc --metric metric --limit limit",
        ];
        let server = MockServer::start().await;
        Mock::given(wiremock::matchers::any())
            .respond_with(ResponseTemplate::new(200).set_body_raw(
                br#"{"value":"synthetic-secret"}"#.to_vec(),
                "application/json",
            ))
            .expect(commands.len() as u64)
            .mount(&server)
            .await;
        for command in commands {
            let args: Vec<String> = command.split_whitespace().map(str::to_owned).collect();
            let result = run_with_env(&args, &Default::default(), Tier::Admin, &Handler).await;
            let error = String::from_utf8(result.stderr).unwrap();
            assert!(
                error.contains("Authentication required"),
                "{command}: {error}"
            );
            let mut request = read::request(&args, "synthetic-secret").unwrap();
            let url = format!(
                "{}{}",
                server.uri(),
                request.uri().path_and_query().unwrap()
            );
            *request.uri_mut() = url.parse::<Uri>().unwrap();
            let response = dispatch(request, "synthetic-secret").await.unwrap();
            assert!(!response.contains("synthetic-secret"));
            assert!(response.contains("[REDACTED]"));
        }
    }
}
