#![forbid(unsafe_code)]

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
            use noko_plugin_gservice_cli::{
                access_token, check_allowed, parse_flags, parse_quota_value, required, serde_json,
            };
            use noko_plugin_gservice_write::{WriteOperation, build_request};
            let index = args
                .iter()
                .position(|arg| arg.starts_with("--"))
                .unwrap_or(args.len());
            let flags = parse_flags(&args[index..])?;
            let words: Vec<&str> = args[..index].iter().map(String::as_str).collect();
            let body = || -> Result<serde_json::Value, &'static str> {
                let value: serde_json::Value =
                    serde_json::from_str(required(&flags, "--request-json")?)
                        .map_err(|_| "Invalid request JSON")?;
                if value.is_object() {
                    Ok(value)
                } else {
                    Err("Request must be a JSON object")
                }
            };
            let op = match words.as_slice() {
                ["projects", "create"] => {
                    check_allowed(&flags, &["--request-json"])?;
                    WriteOperation::ProjectCreate {
                        body: body()?,
                        billing_account: None,
                    }
                }
                ["services", "enable"] => {
                    check_allowed(&flags, &["--project", "--service"])?;
                    WriteOperation::ServiceEnable {
                        project: required(&flags, "--project")?,
                        service: required(&flags, "--service")?,
                    }
                }
                ["services", "disable"] => {
                    check_allowed(&flags, &["--project", "--service"])?;
                    WriteOperation::ServiceDisable {
                        project: required(&flags, "--project")?,
                        service: required(&flags, "--service")?,
                    }
                }
                ["services", "batch-enable"] => {
                    check_allowed(&flags, &["--project", "--services"])?;
                    WriteOperation::ServicesBatchEnable {
                        project: required(&flags, "--project")?,
                        services: required(&flags, "--services")?
                            .split(',')
                            .map(str::to_owned)
                            .collect(),
                    }
                }
                ["api-keys", "create"] => {
                    check_allowed(&flags, &["--project", "--request-json"])?;
                    WriteOperation::ApiKeyCreate {
                        project: required(&flags, "--project")?,
                        body: body()?,
                    }
                }
                ["api-keys", "restrict"] => {
                    check_allowed(&flags, &["--project", "--key", "--request-json"])?;
                    WriteOperation::ApiKeyRestrict {
                        project: required(&flags, "--project")?,
                        key: required(&flags, "--key")?,
                        body: body()?,
                    }
                }
                ["api-keys", "get-key-string"] => {
                    check_allowed(&flags, &["--project", "--key"])?;
                    WriteOperation::ApiKeyString {
                        project: required(&flags, "--project")?,
                        key: required(&flags, "--key")?,
                    }
                }
                ["quotas", "overrides", action @ ("create" | "update")] => {
                    check_allowed(
                        &flags,
                        &[
                            "--project",
                            "--service",
                            "--metric",
                            "--limit",
                            "--override",
                            "--value",
                        ],
                    )?;
                    WriteOperation::QuotaOverride {
                        project: required(&flags, "--project")?,
                        service: required(&flags, "--service")?,
                        metric: required(&flags, "--metric")?,
                        limit: required(&flags, "--limit")?,
                        override_id: if *action == "update" {
                            Some(required(&flags, "--override")?)
                        } else {
                            None
                        },
                        value: parse_quota_value(required(&flags, "--value")?)?,
                    }
                }
                _ => return Err("Command is not yet available".into()),
            };
            let credential = access_token(env, noko_plugin_gservice_cli::Tier::Writer).await?;
            let token = credential.expose_secret();
            let request = build_request(op, token).map_err(|_| "Invalid request")?;
            noko_plugin_gservice_cli::dispatch_detailed(request, token).await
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
        noko_plugin_gservice_cli::Tier::Writer,
        &Handler,
    )
    .await;
    print!("{}", String::from_utf8_lossy(&result.stdout));
    eprint!("{}", String::from_utf8_lossy(&result.stderr));
    if result.exit_code != 0 {
        std::process::exit(result.exit_code);
    }
}
