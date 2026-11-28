#![forbid(unsafe_code)]

struct Handler;
impl noko_plugin_gmarketing_cli::TierHandler for Handler {
    fn handle<'a>(
        &'a self,
        args: &'a [String],
        env: &'a noko_tool_kit::EnvMap,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<String, String>> + 'a>> {
        Box::pin(async move {
            use noko_plugin_gmarketing_cli::{check_allowed, parse_flags, required};
            use noko_plugin_gmarketing_read::json::parse_object;
            use noko_plugin_gmarketing_read::requests::{
                AdMobCollection, AdSenseCollection, ReadOperation, send,
            };
            if args.len() < 2 {
                return Err("Unknown reader command".into());
            }
            let flags = parse_flags(&args[2..])?;
            let query_params;
            let operation = match (args[0].as_str(), args[1].as_str()) {
                ("google-ads", "accessible-customers") => {
                    check_allowed(&flags, &[])?;
                    ReadOperation::AdsAccessibleCustomers
                }
                ("google-ads", "search") => {
                    check_allowed(&flags, &["--customer-id", "--query"])?;
                    ReadOperation::AdsSearch {
                        customer: required(&flags, "--customer-id")?,
                        query: required(&flags, "--query")?,
                    }
                }
                ("google-ads", "agency-search") => {
                    check_allowed(&flags, &["--customer-id"])?;
                    ReadOperation::AdsAgency {
                        customer: required(&flags, "--customer-id")?,
                    }
                }
                ("google-ads", "keyword-ideas") => {
                    check_allowed(&flags, &["--customer-id", "--request-json"])?;
                    ReadOperation::AdsKeywordIdeas {
                        customer: required(&flags, "--customer-id")?,
                        body: parse_object(required(&flags, "--request-json")?)
                            .map_err(|_| "Invalid JSON object")?,
                    }
                }
                ("adsense", "report") => {
                    check_allowed(
                        &flags,
                        &["--account", "--metric", "--dimension", "--date-range"],
                    )?;
                    query_params = flags
                        .iter()
                        .filter_map(|(key, value)| {
                            let query_key = match key.as_str() {
                                "--metric" => "metrics",
                                "--dimension" => "dimensions",
                                "--date-range" => "dateRange",
                                _ => return None,
                            };
                            value.as_ref().map(|v| (query_key.to_owned(), v.clone()))
                        })
                        .collect::<Vec<_>>();
                    if !flags.contains_key("--metric") {
                        return Err("Missing --metric".into());
                    }
                    ReadOperation::AdSenseReport {
                        account: required(&flags, "--account")?,
                        query: &query_params,
                    }
                }
                ("adsense", "sites" | "ad-clients" | "payments" | "policy-issues") => {
                    check_allowed(&flags, &["--account"])?;
                    let collection = match args[1].as_str() {
                        "sites" => AdSenseCollection::Sites,
                        "ad-clients" => AdSenseCollection::AdClients,
                        "payments" => AdSenseCollection::Payments,
                        _ => AdSenseCollection::PolicyIssues,
                    };
                    ReadOperation::AdSenseList {
                        account: required(&flags, "--account")?,
                        collection,
                    }
                }
                ("adsense", "accounts") => {
                    check_allowed(&flags, &[])?;
                    ReadOperation::AdSenseAccounts
                }
                ("admob", "accounts") => {
                    check_allowed(&flags, &[])?;
                    ReadOperation::AdMobAccounts
                }
                ("admob", "apps" | "adunits" | "mediation-groups" | "ad-sources") => {
                    check_allowed(&flags, &["--account", "--version"])?;
                    let collection = match args[1].as_str() {
                        "apps" => AdMobCollection::Apps,
                        "adunits" => AdMobCollection::AdUnits,
                        "mediation-groups" => AdMobCollection::MediationGroups,
                        _ => AdMobCollection::AdSources,
                    };
                    let beta = match flags
                        .get("--version")
                        .and_then(Option::as_deref)
                        .unwrap_or("v1")
                    {
                        "v1" => false,
                        "v1beta" => true,
                        _ => return Err("Unsupported API version".into()),
                    };
                    ReadOperation::AdMobList {
                        account: required(&flags, "--account")?,
                        collection,
                        beta,
                    }
                }
                ("admob", "network-report" | "mediation-report") => {
                    check_allowed(&flags, &["--account", "--version", "--request-json"])?;
                    let account = required(&flags, "--account")?;
                    let body = parse_object(required(&flags, "--request-json")?)
                        .map_err(|_| "Invalid JSON object")?;
                    let beta = match flags
                        .get("--version")
                        .and_then(Option::as_deref)
                        .unwrap_or("v1")
                    {
                        "v1" => false,
                        "v1beta" => true,
                        _ => return Err("Unsupported API version".into()),
                    };
                    match (args[1].as_str(), beta) {
                        ("mediation-report", beta) => ReadOperation::AdMobMediationReport {
                            account,
                            body,
                            beta,
                        },
                        (_, true) => ReadOperation::AdMobBetaNetworkReport { account, body },
                        _ => ReadOperation::AdMobNetworkReport { account, body },
                    }
                }
                ("analytics-data", "run-report" | "check-compatibility") => {
                    check_allowed(&flags, &["--property", "--request-json"])?;
                    let property = required(&flags, "--property")?;
                    let body = parse_object(required(&flags, "--request-json")?)
                        .map_err(|_| "Invalid JSON object")?;
                    if args[1] == "run-report" {
                        ReadOperation::AnalyticsRunReport { property, body }
                    } else {
                        ReadOperation::AnalyticsCheckCompatibility { property, body }
                    }
                }
                ("search-console", "search-analytics") => {
                    check_allowed(&flags, &["--site", "--request-json"])?;
                    ReadOperation::SearchConsoleSearchAnalytics {
                        site: required(&flags, "--site")?,
                        body: parse_object(required(&flags, "--request-json")?)
                            .map_err(|_| "Invalid JSON object")?,
                    }
                }
                ("search-console", "inspect") => {
                    check_allowed(&flags, &["--request-json"])?;
                    ReadOperation::SearchConsoleInspect {
                        body: parse_object(required(&flags, "--request-json")?)
                            .map_err(|_| "Invalid JSON object")?,
                    }
                }
                ("analytics-data", "metadata") => {
                    check_allowed(&flags, &["--property"])?;
                    ReadOperation::AnalyticsMetadata {
                        property: required(&flags, "--property")?,
                    }
                }
                ("search-console", "sites") => {
                    check_allowed(&flags, &[])?;
                    ReadOperation::SearchConsoleSites
                }
                _ => return Err("Unknown reader command".into()),
            };
            let token = env
                .get("NOKO_GOOGLE_MARKETING_ACCESS_TOKEN")
                .ok_or("Authentication required")?;
            let developer = env
                .get("NOKO_GOOGLE_MARKETING_DEVELOPER_TOKEN")
                .map(String::as_str);
            let response = send(
                &noko_plugin_gmarketing_core::http::single_shot_client(),
                operation,
                token,
                developer,
                &tokio_util::sync::CancellationToken::new(),
            )
            .await
            .map_err(|e| e.to_string())?;
            if !response.status.is_success() {
                return Err(format!(
                    "Provider returned HTTP {}",
                    response.status.as_u16()
                ));
            }
            String::from_utf8(response.body).map_err(|_| "Invalid response".to_owned())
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
        noko_plugin_gmarketing_core::MarketingMode::Reader,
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
    async fn duplicate_json_is_rejected_before_authentication() {
        let args = [
            "search-console",
            "inspect",
            "--request-json",
            r#"{"a":1,"a":2}"#,
        ]
        .map(str::to_owned);
        let error = Handler
            .handle(&args, &noko_tool_kit::EnvMap::new())
            .await
            .unwrap_err();
        assert_eq!(error, "Invalid JSON object");
    }
}
