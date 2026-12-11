pub struct Handler;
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
            use noko_plugin_gservice_cli::{access_token, dispatch};
            let credential = access_token(env, noko_plugin_gservice_cli::Tier::Reader).await?;
            let token = credential.expose_secret();
            let request = request(args, token)?;
            dispatch(request, token).await
        })
    }
}

pub(super) fn request(
    args: &[String],
    token: &str,
) -> Result<noko_plugin_gservice_cli::http::Request<noko_plugin_gservice_cli::bytes::Bytes>, String>
{
    use noko_plugin_gservice_cli::{check_allowed, parse_flags, required};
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
    build_request(op, token).map_err(|_| "Invalid request".to_owned())
}
