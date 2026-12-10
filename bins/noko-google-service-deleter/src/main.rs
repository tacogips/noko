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
            use noko_plugin_gservice_cli::{access_token, check_allowed, parse_flags, required};
            use noko_plugin_gservice_remove::{RemoveOperation, build_request};
            let index = args
                .iter()
                .position(|arg| arg.starts_with("--"))
                .unwrap_or(args.len());
            let flags = parse_flags(&args[index..])?;
            let words: Vec<&str> = args[..index].iter().map(String::as_str).collect();
            let op = match words.as_slice() {
                ["projects", "delete"] => {
                    check_allowed(&flags, &["--project"])?;
                    RemoveOperation::ProjectDelete {
                        project: required(&flags, "--project")?,
                    }
                }
                ["projects", "undelete"] => {
                    check_allowed(&flags, &["--project"])?;
                    RemoveOperation::ProjectUndelete {
                        project: required(&flags, "--project")?,
                    }
                }
                ["api-keys", "delete"] => {
                    check_allowed(&flags, &["--project", "--key"])?;
                    RemoveOperation::ApiKeyDelete {
                        project: required(&flags, "--project")?,
                        key: required(&flags, "--key")?,
                    }
                }
                ["api-keys", "undelete"] => {
                    check_allowed(&flags, &["--project", "--key"])?;
                    RemoveOperation::ApiKeyUndelete {
                        project: required(&flags, "--project")?,
                        key: required(&flags, "--key")?,
                    }
                }
                ["quotas", "overrides", "delete"] => {
                    check_allowed(
                        &flags,
                        &[
                            "--project",
                            "--service",
                            "--metric",
                            "--limit",
                            "--override",
                        ],
                    )?;
                    RemoveOperation::QuotaOverride {
                        project: required(&flags, "--project")?,
                        service: required(&flags, "--service")?,
                        metric: required(&flags, "--metric")?,
                        limit: required(&flags, "--limit")?,
                        override_id: required(&flags, "--override")?,
                    }
                }
                _ => return Err("Command is not yet available".into()),
            };
            let credential = access_token(env, noko_plugin_gservice_cli::Tier::Deleter).await?;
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
        noko_plugin_gservice_cli::Tier::Deleter,
        &Handler,
    )
    .await;
    print!("{}", String::from_utf8_lossy(&result.stdout));
    eprint!("{}", String::from_utf8_lossy(&result.stderr));
    if result.exit_code != 0 {
        std::process::exit(result.exit_code);
    }
}
