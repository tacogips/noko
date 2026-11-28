#![forbid(unsafe_code)]

struct Handler;
impl noko_plugin_gservice_cli::TierHandler for Handler {
    fn handle<'a>(
        &'a self,
        args: &'a [String],
        env: &'a noko_tool_kit::EnvMap,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<String, String>> + 'a>> {
        Box::pin(async move {
            use noko_plugin_gservice_cli::{
                access_token, check_allowed, dispatch, parse_flags, required,
            };
            use noko_plugin_gservice_read::{ReadOperation, build_request};
            let index = args
                .iter()
                .position(|arg| arg.starts_with("--"))
                .unwrap_or(args.len());
            let flags = parse_flags(&args[index..])?;
            let words: Vec<&str> = args[..index].iter().map(String::as_str).collect();
            let op = match words.as_slice() {
                ["services", "list"] => {
                    check_allowed(&flags, &["--project"])?;
                    ReadOperation::ServicesList {
                        project: required(&flags, "--project")?,
                    }
                }
                ["services", "get"] => {
                    check_allowed(&flags, &["--project", "--service"])?;
                    ReadOperation::ServiceGet {
                        project: required(&flags, "--project")?,
                        service: required(&flags, "--service")?,
                    }
                }
                ["operations", "get"] => {
                    check_allowed(&flags, &["--operation"])?;
                    ReadOperation::OperationGet {
                        operation: required(&flags, "--operation")?,
                    }
                }
                ["iam", "permissions", "test"] => {
                    check_allowed(&flags, &["--project", "--permissions"])?;
                    ReadOperation::IamPermissions {
                        project: required(&flags, "--project")?,
                        permissions: required(&flags, "--permissions")?
                            .split(',')
                            .map(str::to_owned)
                            .collect(),
                    }
                }
                ["api-keys", "list"] => {
                    check_allowed(&flags, &["--project"])?;
                    ReadOperation::ApiKeysList {
                        project: required(&flags, "--project")?,
                    }
                }
                ["api-keys", "get"] => {
                    check_allowed(&flags, &["--project", "--key"])?;
                    ReadOperation::ApiKeyGet {
                        project: required(&flags, "--project")?,
                        key: required(&flags, "--key")?,
                    }
                }
                ["billing", "accounts", "list"] => {
                    check_allowed(&flags, &[])?;
                    ReadOperation::BillingAccountsList
                }
                ["billing", "accounts", "get"] => {
                    check_allowed(&flags, &["--account"])?;
                    ReadOperation::BillingAccountGet {
                        account: required(&flags, "--account")?,
                    }
                }
                ["billing", "projects", "get"] => {
                    check_allowed(&flags, &["--project"])?;
                    ReadOperation::BillingProjectGet {
                        project: required(&flags, "--project")?,
                    }
                }
                ["quotas", "limits" | "usage", "list"] => {
                    check_allowed(&flags, &["--project", "--service"])?;
                    ReadOperation::QuotaMetrics {
                        project: required(&flags, "--project")?,
                        service: required(&flags, "--service")?,
                    }
                }
                ["quotas", "overrides", "list"] => {
                    check_allowed(&flags, &["--project", "--service", "--metric", "--limit"])?;
                    ReadOperation::QuotaOverrides {
                        project: required(&flags, "--project")?,
                        service: required(&flags, "--service")?,
                        metric: required(&flags, "--metric")?,
                        limit: required(&flags, "--limit")?,
                    }
                }
                _ => return Err("Command is not yet available".into()),
            };
            let credential = access_token(env, noko_plugin_gservice_cli::Tier::Reader).await?;
            let token = credential.expose_secret();
            let request = build_request(op, token).map_err(|_| "Invalid request")?;
            dispatch(request, token).await.map_err(str::to_owned)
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
        noko_plugin_gservice_cli::Tier::Reader,
        &Handler,
    )
    .await;
    print!("{}", String::from_utf8_lossy(&result.stdout));
    eprint!("{}", String::from_utf8_lossy(&result.stderr));
    if result.exit_code != 0 {
        std::process::exit(result.exit_code);
    }
}
