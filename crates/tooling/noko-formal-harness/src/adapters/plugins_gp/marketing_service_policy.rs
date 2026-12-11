use crate::adapter::{AdapterEntry, AdapterKind};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "marketingLinkedCrates",
        kind: AdapterKind::Direct {
            call: marketing_linked,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "marketingTierCrate",
        kind: AdapterKind::Direct {
            call: marketing_tier_crate,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "maxCampaignBudgetMicros",
        kind: AdapterKind::Direct { call: budget },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "marketingNetworkCalls",
        kind: AdapterKind::Direct {
            call: campaign_network_calls,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "marketingValidateOnly",
        kind: AdapterKind::Direct {
            call: campaign_validate_only,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "canApplyCampaign",
        kind: AdapterKind::Direct { call: can_apply },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "admobAllows",
        kind: AdapterKind::Direct { call: admob },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "stepLink",
        kind: AdapterKind::Direct { call: step_link },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "linkCompleted",
        kind: AdapterKind::Direct {
            call: link_completed,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "serviceLinkedCrates",
        kind: AdapterKind::Direct {
            call: service_linked,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "serviceTierCrate",
        kind: AdapterKind::Direct {
            call: service_tier_crate,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "serviceAllows",
        kind: AdapterKind::Direct {
            call: service_allows,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "applyBillingPlan",
        kind: AdapterKind::Relational {
            call: billing_plan,
            relation: billing_relation,
            why: "A signed Rust plan and replay marker represent the abstract digest, signature, expiry, fingerprint and store.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "validQuotaOverride",
        kind: AdapterKind::Direct {
            call: quota_override,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "pollNextSleep",
        kind: AdapterKind::KnownDivergence {
            call: poll_sleep,
            relation: poll_sleep_relation,
            finding: "P9-DIV-GP-A-03: Rust rejects a zero interval or expired deadline while the model returns zero.",
            applies: poll_sleep_applies,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "canPoll",
        kind: AdapterKind::Direct { call: can_poll },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingServicePolicy",
        function: "apiKeysErrorCode",
        kind: AdapterKind::Direct { call: api_error },
    },
];

fn budget(args: &serde_json::Value) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    crate::canon::exact_keys(args, &[])
        .map_err(|e| crate::adapter::AdapterError::Decode(e.to_string()))?;
    Ok(serde_json::json!(
        noko_plugin_gmarketing_core::MAX_CAMPAIGN_BUDGET_MICROS.to_string()
    ))
}

struct ProbeClock {
    now: noko_clock::InstantUtc,
    sleep: std::sync::Mutex<Option<std::time::Duration>>,
}
impl noko_clock::Clock for ProbeClock {
    fn now(&self) -> noko_clock::InstantUtc {
        self.now
    }
    fn sleep(
        &self,
        duration: std::time::Duration,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + '_>> {
        if let Ok(mut slot) = self.sleep.lock() {
            *slot = Some(duration);
        }
        Box::pin(std::future::pending())
    }
    fn sleep_until(
        &self,
        _deadline: noko_clock::InstantUtc,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + '_>> {
        Box::pin(std::future::pending())
    }
}
fn probe(
    args: &serde_json::Value,
    sleep: bool,
) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    use crate::adapter::AdapterError;
    use std::{
        future::Future,
        task::{Context, Poll, Waker},
        time::Duration,
    };
    let num = |key: &str| {
        crate::canon::decode_u64(&args[key]).map_err(|_| AdapterError::Decode(key.into()))
    };
    let (now, deadline, interval) = if sleep {
        let rem = num("remaining")?;
        (0, rem, num("interval")?)
    } else {
        (num("now")?, num("deadline")?, 1)
    };
    if deadline > 1_000_000 || now > 1_000_000 {
        return Err(AdapterError::Domain("poll probe domain".into()));
    }
    let instant = chrono::DateTime::from_timestamp(now as i64, 0)
        .ok_or_else(|| AdapterError::Domain("now".into()))?;
    let end = chrono::DateTime::from_timestamp(deadline as i64, 0)
        .ok_or_else(|| AdapterError::Domain("deadline".into()))?;
    let clock = ProbeClock {
        now: instant,
        sleep: std::sync::Mutex::new(None),
    };
    let mut future = Box::pin(noko_plugin_gservice_core::poll::poll_operation(
        &clock,
        end,
        Duration::from_secs(interval),
        || async move { Ok::<_, ()>(if sleep { None } else { Some(()) }) },
    ));
    let result = future
        .as_mut()
        .poll(&mut Context::from_waker(Waker::noop()));
    if sleep {
        if matches!(
            result,
            Poll::Ready(Err(
                noko_plugin_gservice_core::poll::PollError::InvalidInterval
            ))
        ) {
            return Ok(serde_json::json!("invalidInterval"));
        }
        if matches!(
            result,
            Poll::Ready(Err(
                noko_plugin_gservice_core::poll::PollError::DeadlineExceeded
            ))
        ) {
            return Ok(serde_json::json!("deadlineExceeded"));
        }
        let seconds = clock
            .sleep
            .lock()
            .map_err(|_| AdapterError::Rust("clock lock".into()))?
            .ok_or_else(|| AdapterError::Rust("poll did not sleep".into()))?
            .as_secs();
        Ok(serde_json::json!(seconds.to_string()))
    } else {
        Ok(serde_json::json!(matches!(result, Poll::Ready(Ok(())))))
    }
}
fn can_poll(args: &serde_json::Value) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    probe(args, false)
}
fn poll_sleep(args: &serde_json::Value) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    probe(args, true)
}

fn poll_sleep_relation(
    args: &serde_json::Value,
    actual: &serde_json::Value,
    expected: &serde_json::Value,
) -> bool {
    let interval = crate::canon::decode_u64(&args["interval"]);
    let remaining = crate::canon::decode_u64(&args["remaining"]);
    match (interval, remaining) {
        (Ok(0), Ok(_)) => actual == "invalidInterval" && expected == "0",
        (Ok(_), Ok(0)) => actual == "deadlineExceeded" && expected == "0",
        (Ok(_), Ok(_)) => actual == expected,
        _ => false,
    }
}

fn poll_sleep_applies(args: &serde_json::Value) -> bool {
    matches!(crate::canon::decode_u64(&args["interval"]), Ok(0))
        || matches!(crate::canon::decode_u64(&args["remaining"]), Ok(0))
}

fn can_apply(args: &serde_json::Value) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    use crate::adapter::AdapterError;
    crate::canon::exact_keys(args, &["budgetMicros", "confirmCustomer", "targetCustomer"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let budget = crate::canon::decode_u64(&args["budgetMicros"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let target = args["targetCustomer"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("targetCustomer".into()))?;
    let confirm = args["confirmCustomer"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("confirmCustomer".into()))?;
    Ok(serde_json::json!(
        noko_plugin_gmarketing_write::check_campaign(
            noko_plugin_gmarketing_core::Action::Apply,
            budget,
            target,
            Some(confirm)
        )
        .is_ok()
    ))
}
fn admob(args: &serde_json::Value) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    use crate::adapter::AdapterError;
    crate::canon::exact_keys(args, &["a"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let action = match args["a"]["kind"].as_str() {
        Some("plan") => noko_plugin_gmarketing_core::Action::Plan,
        Some("validate") => noko_plugin_gmarketing_core::Action::Validate,
        Some("apply") => noko_plugin_gmarketing_core::Action::Apply,
        _ => return Err(AdapterError::Decode("action".into())),
    };
    Ok(serde_json::json!(
        noko_plugin_gmarketing_write::check_admob_action(action).is_ok()
    ))
}
fn link_progress(
    value: &serde_json::Value,
) -> Result<noko_plugin_gmarketing_admin::LinkProgress, crate::adapter::AdapterError> {
    use crate::adapter::AdapterError;
    let boolean = |key: &str| {
        value[key]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let p = noko_plugin_gmarketing_admin::LinkProgress {
        invite_done: boolean("inviteDone")?,
        lookup_done: boolean("lookupDone")?,
        accept_done: boolean("acceptDone")?,
        halted: boolean("halted")?,
    };
    if (p.lookup_done && !p.invite_done) || (p.accept_done && !p.lookup_done) {
        return Err(AdapterError::Domain("unreachable link progress".into()));
    }
    Ok(p)
}
fn link_step(
    value: &serde_json::Value,
) -> Result<noko_plugin_gmarketing_admin::LinkStep, crate::adapter::AdapterError> {
    use noko_plugin_gmarketing_admin::LinkStep;
    match value["kind"].as_str() {
        Some("invite") => Ok(LinkStep::Invite),
        Some("lookup") => Ok(LinkStep::Lookup),
        Some("accept") => Ok(LinkStep::Accept),
        _ => Err(crate::adapter::AdapterError::Decode("step".into())),
    }
}
fn step_link(args: &serde_json::Value) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    use crate::adapter::AdapterError;
    crate::canon::exact_keys(args, &["p", "step", "success"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let mut p = link_progress(&args["p"])?;
    let step = link_step(&args["step"])?;
    let success = args["success"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("success".into()))?;
    p.record(step, success);
    Ok(
        serde_json::json!({"inviteDone":p.invite_done,"lookupDone":p.lookup_done,"acceptDone":p.accept_done,"halted":p.halted}),
    )
}
fn link_completed(
    args: &serde_json::Value,
) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    use crate::adapter::AdapterError;
    use noko_plugin_gmarketing_admin::LinkStep;
    crate::canon::exact_keys(args, &["p", "a"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let p = link_progress(&args["p"])?;
    Ok(serde_json::json!(match link_step(&args["a"])? {
        LinkStep::Invite => p.invite_done,
        LinkStep::Lookup => p.lookup_done,
        LinkStep::Accept => p.accept_done,
    }))
}

struct CampaignProbe(std::sync::Mutex<Vec<serde_json::Value>>);
impl noko_plugin_gmarketing_core::ads::AdsTransport for CampaignProbe {
    fn post<'a>(
        &'a self,
        _: &'a str,
        _: &'a str,
        body: serde_json::Value,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<serde_json::Value, noko_plugin_gmarketing_core::ads::AdsError>,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            if let Ok(mut calls) = self.0.lock() {
                calls.push(body.clone());
            }
            Ok(body)
        })
    }
}
fn campaign_probe(args: &serde_json::Value) -> Result<(usize, bool), crate::adapter::AdapterError> {
    use crate::adapter::AdapterError;
    use std::future::Future;
    crate::canon::exact_keys(args, &["a"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let action = match args["a"]["kind"].as_str() {
        Some("plan") => noko_plugin_gmarketing_core::Action::Plan,
        Some("validate") => noko_plugin_gmarketing_core::Action::Validate,
        Some("apply") => noko_plugin_gmarketing_core::Action::Apply,
        _ => return Err(AdapterError::Decode("action".into())),
    };
    let probe = CampaignProbe(std::sync::Mutex::new(Vec::new()));
    let campaign = noko_plugin_gmarketing_write::campaign::Campaign {
        customer: "123",
        name: "test",
        budget_micros: 1,
    };
    let mut task = Box::pin(noko_plugin_gmarketing_write::campaign::campaign(
        &probe,
        action,
        &campaign,
        Some("123"),
    ));
    let result = task
        .as_mut()
        .poll(&mut std::task::Context::from_waker(std::task::Waker::noop()));
    let std::task::Poll::Ready(Ok(body)) = result else {
        return Err(AdapterError::Rust("campaign probe failed".into()));
    };
    let calls = probe
        .0
        .lock()
        .map_err(|_| AdapterError::Rust("campaign probe lock".into()))?
        .len();
    Ok((
        calls,
        body["validateOnly"]
            .as_bool()
            .ok_or_else(|| AdapterError::Rust("missing validateOnly".into()))?,
    ))
}
fn campaign_network_calls(
    args: &serde_json::Value,
) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    Ok(serde_json::json!(campaign_probe(args)?.0.to_string()))
}
fn campaign_validate_only(
    args: &serde_json::Value,
) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    Ok(serde_json::json!(campaign_probe(args)?.1))
}
fn quota_override(
    args: &serde_json::Value,
) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    use crate::adapter::AdapterError;
    use noko_plugin_gservice_write::{WriteOperation, build_request};
    crate::canon::exact_keys(args, &["v"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let value =
        crate::canon::decode_i64(&args["v"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(serde_json::json!(
        build_request(
            WriteOperation::QuotaOverride {
                project: "p",
                service: "s",
                metric: "m",
                limit: "l",
                override_id: None,
                value
            },
            "token"
        )
        .is_ok()
    ))
}

fn service_allows(
    args: &serde_json::Value,
) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    use crate::adapter::AdapterError;
    use noko_plugin_gservice_cli::Tier;
    use std::future::Future;
    crate::canon::exact_keys(args, &["a", "b"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let tier = match args["a"]["kind"].as_str() {
        Some("auth") => Tier::Auth,
        Some("reader") => Tier::Reader,
        Some("writer") => Tier::Writer,
        Some("deleter") => Tier::Deleter,
        Some("admin") => Tier::Admin,
        _ => return Err(AdapterError::Decode("tier".into())),
    };
    let words: &[&str] = match args["b"]["kind"].as_str() {
        Some("readOp") => &["services", "list"],
        Some("writeOp") => &["services", "enable"],
        Some("deleteOp") => &["projects", "delete"],
        Some("billingAdminOp") => &["billing", "projects", "link", "plan"],
        _ => return Err(AdapterError::Decode("operation".into())),
    };
    let words: Vec<String> = words.iter().map(ToString::to_string).collect();
    let env = noko_tool_kit::EnvMap::new();
    let handler = noko_plugin_gservice_cli::UnavailableHandler;
    let mut task = Box::pin(noko_plugin_gservice_cli::run_with_env(
        &words, &env, tier, &handler,
    ));
    match task
        .as_mut()
        .poll(&mut std::task::Context::from_waker(std::task::Waker::noop()))
    {
        std::task::Poll::Ready(result) if result.exit_code == 5 => Ok(serde_json::json!(false)),
        std::task::Poll::Ready(result) if result.exit_code == 2 => Ok(serde_json::json!(true)),
        _ => Err(AdapterError::Rust("tier probe failed".into())),
    }
}
fn api_error(args: &serde_json::Value) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    use crate::adapter::AdapterError;
    use noko_plugin_gservice_read::ApiKeysFailure;
    crate::canon::exact_keys(args, &["status"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let status = crate::canon::decode_u64(&args["status"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let status =
        u16::try_from(status).map_err(|_| AdapterError::Domain("status exceeds u16".into()))?;
    if (200..300).contains(&status) {
        return Err(AdapterError::Domain("success is not a failure".into()));
    }
    let kind = match noko_plugin_gservice_read::classify_api_keys_failure(status, None) {
        ApiKeysFailure::RateLimited => "rateLimited",
        ApiKeysFailure::ProviderError => "providerError",
        ApiKeysFailure::ClientError => "clientError",
    };
    Ok(serde_json::json!({"kind":kind,"fields":{}}))
}

fn graph_dependencies(
    args: &serde_json::Value,
    family: &str,
) -> Result<(String, Vec<String>), crate::adapter::AdapterError> {
    use crate::adapter::AdapterError;
    crate::canon::exact_keys(args, &["a"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let tier = args["a"]["kind"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("tier".into()))?;
    if !["reader", "writer", "deleter", "admin"].contains(&tier)
        && !(family == "service" && tier == "auth")
    {
        return Err(AdapterError::Decode("tier".into()));
    }
    static GRAPH: std::sync::OnceLock<Result<noko_archtest::metadata::WorkspaceGraph, String>> =
        std::sync::OnceLock::new();
    let graph = GRAPH
        .get_or_init(|| {
            let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
            noko_archtest::metadata::WorkspaceGraph::load(&root).map_err(|e| e.to_string())
        })
        .as_ref()
        .map_err(|e| AdapterError::Rust(e.clone()))?;
    let binary = format!("noko-google-{family}-{tier}");
    let package = graph
        .packages
        .iter()
        .find(|p| p.name == binary)
        .ok_or_else(|| AdapterError::Rust(format!("missing package {binary}")))?;
    let prefix = if family == "service" {
        "noko-plugin-gservice-"
    } else {
        "noko-plugin-gmarketing-"
    };
    let dependencies = package
        .dependencies
        .iter()
        .filter_map(|name| name.strip_prefix(prefix).map(str::to_owned))
        .collect();
    Ok((tier.to_owned(), dependencies))
}
fn linked(
    args: &serde_json::Value,
    family: &str,
) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    let (_, dependencies) = graph_dependencies(args, family)?;
    let ordered = ["core", "read", "write", "remove", "admin", "cli"];
    Ok(serde_json::Value::Array(
        ordered
            .into_iter()
            .filter(|name| dependencies.iter().any(|d| d == name))
            .map(|kind| serde_json::json!({"kind":kind,"fields":{}}))
            .collect(),
    ))
}
fn tier_crate(
    args: &serde_json::Value,
    family: &str,
) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    use crate::adapter::AdapterError;
    let (tier, dependencies) = graph_dependencies(args, family)?;
    let name = match tier.as_str() {
        "reader" => Some("read"),
        "writer" => Some("write"),
        "deleter" => Some("remove"),
        "admin" => Some("admin"),
        "auth" => None,
        _ => return Err(AdapterError::Decode("tier".into())),
    };
    match name {
        Some(name) if dependencies.iter().any(|d| d == name) => {
            Ok(serde_json::json!({"kind":name,"fields":{}}))
        }
        Some(_) => Err(AdapterError::Rust("tier crate missing from graph".into())),
        None => Ok(serde_json::Value::Null),
    }
}
fn marketing_linked(
    args: &serde_json::Value,
) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    linked(args, "marketing")
}
fn marketing_tier_crate(
    args: &serde_json::Value,
) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    tier_crate(args, "marketing")
}
fn service_linked(
    args: &serde_json::Value,
) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    linked(args, "service")
}
fn service_tier_crate(
    args: &serde_json::Value,
) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    tier_crate(args, "service")
}

struct BillingProbe {
    fingerprint: String,
    updates: usize,
}
impl noko_plugin_gservice_admin::BillingBackend for BillingProbe {
    fn fingerprint(&mut self, _: &str) -> Result<String, noko_plugin_gservice_admin::BillingError> {
        Ok(self.fingerprint.clone())
    }
    fn update(&mut self, _: &str, _: &str) -> Result<(), noko_plugin_gservice_admin::BillingError> {
        self.updates += 1;
        Ok(())
    }
}
fn billing_plan(
    args: &serde_json::Value,
) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    use crate::adapter::AdapterError;
    use noko_plugin_gservice_admin::{BillingError, apply_billing_change, plan_billing_change};
    crate::canon::exact_keys(args, &["now", "plan", "store"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let p = &args["plan"];
    let string = |k: &str| p[k].as_str().ok_or_else(|| AdapterError::Decode(k.into()));
    let now =
        crate::canon::decode_u64(&args["now"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let expiry = crate::canon::decode_u64(&p["expiresAt"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let signature_valid = p["signatureValid"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("signatureValid".into()))?;
    let store = args["store"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("store".into()))?;
    let already = store
        .iter()
        .any(|entry| entry[0].as_str() == Some(string("planId").unwrap_or_default()));
    let fingerprint_ok = string("expectedFingerprint")? == string("liveFingerprint")?;
    let digest_ok = string("expectedDigest")? == string("actualDigest")?;
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let path = dir
        .path()
        .canonicalize()
        .map_err(|e| AdapterError::Rust(e.to_string()))?
        .join("replay");
    std::fs::create_dir(&path).map_err(|e| AdapterError::Rust(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let key = [7u8; 32];
    let mut plan = plan_billing_change("projects/p", "", "before", 0, 60, &key)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    if already {
        noko_plugin_gservice_admin::formal_hooks::consume_plan(&plan, &path)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    // Replay a plan file changed after it was produced, before apply reads it.
    let plan_path = dir.path().join("plan.json");
    let encoded = serde_json::to_vec(&plan).map_err(|e| AdapterError::Rust(e.to_string()))?;
    std::fs::write(&plan_path, encoded).map_err(|e| AdapterError::Rust(e.to_string()))?;
    if !digest_ok {
        plan.billing_account = "billingAccounts/swapped".into();
        let swapped = serde_json::to_vec(&plan).map_err(|e| AdapterError::Rust(e.to_string()))?;
        std::fs::write(&plan_path, swapped).map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    plan = serde_json::from_slice(
        &std::fs::read(&plan_path).map_err(|e| AdapterError::Rust(e.to_string()))?,
    )
    .map_err(|e| AdapterError::Rust(e.to_string()))?;
    if !signature_valid {
        plan.signature.clear();
    }
    let mut backend = BillingProbe {
        fingerprint: if fingerprint_ok { "before" } else { "changed" }.into(),
        updates: 0,
    };
    let outcome = match apply_billing_change(
        &plan,
        &key,
        if now >= expiry { 60 } else { 1 },
        &path,
        &mut backend,
    ) {
        Ok(()) => "ok",
        Err(BillingError::InvalidDigest) => "invalidDigest",
        Err(BillingError::InvalidSignature) => "invalidSignature",
        Err(BillingError::Expired) => "expired",
        Err(BillingError::FingerprintDrift) => "fingerprintDrift",
        Err(BillingError::AlreadyConsumed) => "alreadyConsumed",
        Err(e) => return Err(AdapterError::Rust(e.to_string())),
    };
    let marker = path.join(format!("consumed-{}", plan.plan_id)).exists();
    Ok(
        serde_json::json!({"outcome":outcome,"updates":backend.updates,"marker":marker,"already":already}),
    )
}
fn billing_relation(
    _: &serde_json::Value,
    actual: &serde_json::Value,
    expected: &serde_json::Value,
) -> bool {
    let expected_outcome = if expected["kind"] == "ok" {
        Some("ok")
    } else {
        expected["error"]["kind"].as_str()
    };
    let success = expected_outcome == Some("ok");
    actual["outcome"].as_str() == expected_outcome
        && actual["updates"].as_u64() == Some(u64::from(success))
        && actual["marker"].as_bool() == Some(success || actual["already"].as_bool() == Some(true))
}
