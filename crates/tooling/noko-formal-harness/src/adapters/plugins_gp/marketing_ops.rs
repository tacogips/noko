use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_plugin_gmarketing_admin::{LinkProgress, LinkStep};
use noko_plugin_gmarketing_core::{Action, MarketingMode, Product};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "envScopeOverrideRejected",
        kind: AdapterKind::Direct {
            call: env_scope_override,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "flagsAllowed",
        kind: AdapterKind::Direct {
            call: flags_allowed,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "profilesAllowed",
        kind: AdapterKind::Relational {
            call: profiles_allowed,
            relation: |_, a, b| a == b,
            why: "Generate profile TOML from bounded-character IDs and exercise parse_profiles.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "flagsFixtureAccepted",
        kind: AdapterKind::Relational {
            call: flags_fixture,
            relation: |_, a, b| a == b,
            why: "Run parse_flags on bounded synthetic command-line fixtures.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "profilesFixtureAccepted",
        kind: AdapterKind::Relational {
            call: profiles_fixture,
            relation: |_, a, b| a == b,
            why: "Parse bounded synthetic TOML documents without accessing the filesystem.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "campaignTrace",
        kind: AdapterKind::Relational {
            call: campaign_trace,
            relation: |_, a, b| a == b,
            why: "Run campaign against an injected transport recording validate-only dispatches.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "removalTrace",
        kind: AdapterKind::Relational {
            call: removal_trace,
            relation: |_, a, b| a == b,
            why: "Run removal against an injected transport recording validate-only dispatches.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "linkCalls",
        kind: AdapterKind::Relational {
            call: link_calls,
            relation: |_, a, b| a == b,
            why: "Run link with an injected executor recording each step and a synthetic failure.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "parseObjectFixture",
        kind: AdapterKind::Relational {
            call: json_fixture,
            relation: |_, a, b| a == b,
            why: "Compare a finite set of raw JSON parser boundary fixtures.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "readRequest",
        kind: AdapterKind::Relational {
            call: read_request,
            relation: |_, a, b| a == b,
            why: "Build real requests with synthetic resource identifiers and inspect method and URL.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "objectAccepted",
        kind: AdapterKind::Relational {
            call: object_accepted,
            relation: |_, a, b| a == b,
            why: "Synthetic JSON includes nested duplicate keys to exercise the parser.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "removalAllowed",
        kind: AdapterKind::Relational {
            call: removal,
            relation: |_, a, b| a == b,
            why: "Synthetic resources and confirmations exercise the removal preflight.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "parseProduct",
        kind: AdapterKind::Direct {
            call: parse_product,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "parseAction",
        kind: AdapterKind::Direct { call: parse_action },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "productScopes",
        kind: AdapterKind::Direct {
            call: product_scopes,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "nextLinkStep",
        kind: AdapterKind::Direct { call: next_step },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "recordLink",
        kind: AdapterKind::Direct { call: record },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "campaignAllowed",
        kind: AdapterKind::Direct { call: campaign },
    },
    AdapterEntry {
        module: "Plugins.Google.MarketingOps",
        function: "authFlagAllowed",
        kind: AdapterKind::Direct { call: auth_flag },
    },
];

fn env_scope_override(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["overridePresent"]).map_err(|e| invalid(&e.to_string()))?;
    let present = args["overridePresent"]
        .as_bool()
        .ok_or_else(|| invalid("overridePresent"))?;
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert("HOME".into(), dir.path().to_string_lossy().into_owned());
    let words = ["auth", "logout", "--product", "adsense"].map(str::to_owned);
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let baseline = runtime.block_on(noko_plugin_gmarketing_cli::auth::run(
        &words,
        &env,
        MarketingMode::Reader,
    ));
    if baseline.exit_code != 0 {
        return Err(AdapterError::Rust(
            "auth scope probe baseline failed".into(),
        ));
    }
    if !present {
        return Ok(json!(false));
    }
    env.insert(
        "GOOGLE_MARKETING_GATEWAY_SCOPE".into(),
        "synthetic-override".into(),
    );
    let result = runtime.block_on(noko_plugin_gmarketing_cli::auth::run(
        &words,
        &env,
        MarketingMode::Reader,
    ));
    Ok(json!(result.exit_code != 0))
}
fn invalid(s: &str) -> AdapterError {
    AdapterError::Decode(s.to_owned())
}
fn bool_field(v: &Value, key: &str) -> Result<bool, AdapterError> {
    v[key].as_bool().ok_or_else(|| invalid(key))
}
fn progress(v: &Value) -> Result<LinkProgress, AdapterError> {
    crate::canon::exact_keys(v, &["inviteDone", "lookupDone", "acceptDone", "halted"])
        .map_err(|e| invalid(&e.to_string()))?;
    Ok(LinkProgress {
        invite_done: bool_field(v, "inviteDone")?,
        lookup_done: bool_field(v, "lookupDone")?,
        accept_done: bool_field(v, "acceptDone")?,
        halted: bool_field(v, "halted")?,
    })
}
fn encode_progress(p: LinkProgress) -> Value {
    json!({"inviteDone":p.invite_done,"lookupDone":p.lookup_done,"acceptDone":p.accept_done,"halted":p.halted})
}
fn variant(v: &Value) -> Result<&str, AdapterError> {
    crate::canon::exact_keys(v, &["kind", "fields"]).map_err(|e| invalid(&e.to_string()))?;
    crate::canon::exact_keys(&v["fields"], &[]).map_err(|e| invalid(&e.to_string()))?;
    v["kind"].as_str().ok_or_else(|| invalid("kind"))
}
fn step(v: &Value) -> Result<LinkStep, AdapterError> {
    match variant(v)? {
        "invite" => Ok(LinkStep::Invite),
        "lookup" => Ok(LinkStep::Lookup),
        "accept" => Ok(LinkStep::Accept),
        _ => Err(invalid("step")),
    }
}
fn next_step(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["p"]).map_err(|e| invalid(&e.to_string()))?;
    Ok(match progress(&v["p"])?.next_step() {
        None => Value::Null,
        Some(s) => {
            json!({"kind":match s {LinkStep::Invite => "invite", LinkStep::Lookup => "lookup", LinkStep::Accept => "accept"},"fields":{}})
        }
    })
}
fn record(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["p", "step", "success"]).map_err(|e| invalid(&e.to_string()))?;
    let mut p = progress(&v["p"])?;
    p.record(step(&v["step"])?, bool_field(v, "success")?);
    Ok(encode_progress(p))
}
fn campaign(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["action", "budget", "customer", "confirmation"])
        .map_err(|e| invalid(&e.to_string()))?;
    let action = match variant(&v["action"])? {
        "plan" => Action::Plan,
        "validate" => Action::Validate,
        "apply" => Action::Apply,
        _ => return Err(invalid("action")),
    };
    let budget = crate::canon::decode_u64(&v["budget"]).map_err(|e| invalid(&e.to_string()))?;
    let customer = v["customer"].as_str().ok_or_else(|| invalid("customer"))?;
    let confirmation = if v["confirmation"].is_null() {
        None
    } else {
        Some(
            v["confirmation"]
                .as_str()
                .ok_or_else(|| invalid("confirmation"))?,
        )
    };
    Ok(json!(
        noko_plugin_gmarketing_write::check_campaign(action, budget, customer, confirmation)
            .is_ok()
    ))
}
fn auth_flag(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["flag"]).map_err(|e| invalid(&e.to_string()))?;
    let flag = v["flag"].as_str().ok_or_else(|| invalid("flag"))?;
    let flags = std::collections::BTreeMap::from([(flag.to_owned(), None)]);
    Ok(json!(
        noko_plugin_gmarketing_cli::check_allowed(
            &flags,
            &["--product", "--profile", "--no-browser"]
        )
        .is_ok()
    ))
}

fn value_string(v: &Value) -> Result<&str, AdapterError> {
    crate::canon::exact_keys(v, &["value"]).map_err(|e| invalid(&e.to_string()))?;
    v["value"].as_str().ok_or_else(|| invalid("value"))
}
fn product_name(product: Product) -> &'static str {
    match product {
        Product::GoogleAds => "googleAds",
        Product::AdSense => "adSense",
        Product::AdMob => "adMob",
        Product::AnalyticsData => "analyticsData",
        Product::SearchConsole => "searchConsole",
    }
}
fn parse_product(v: &Value) -> Result<Value, AdapterError> {
    Ok(
        match noko_plugin_gmarketing_cli::parse_product(value_string(v)?) {
            Some(p) => json!({"kind":product_name(p),"fields":{}}),
            None => Value::Null,
        },
    )
}
fn parse_action(v: &Value) -> Result<Value, AdapterError> {
    Ok(
        match noko_plugin_gmarketing_cli::parse_action(value_string(v)?) {
            Ok(action) => {
                json!({"kind":match action { Action::Plan => "plan", Action::Validate => "validate", Action::Apply => "apply" },"fields":{}})
            }
            Err(_) => Value::Null,
        },
    )
}
fn product_scopes(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["tier", "product"]).map_err(|e| invalid(&e.to_string()))?;
    let tier = match variant(&v["tier"])? {
        "reader" => MarketingMode::Reader,
        "writer" => MarketingMode::Writer,
        "deleter" => MarketingMode::Deleter,
        "admin" => MarketingMode::Admin,
        _ => return Err(invalid("tier")),
    };
    let product = match variant(&v["product"])? {
        "googleAds" => Product::GoogleAds,
        "adSense" => Product::AdSense,
        "adMob" => Product::AdMob,
        "analyticsData" => Product::AnalyticsData,
        "searchConsole" => Product::SearchConsole,
        _ => return Err(invalid("product")),
    };
    Ok(json!(noko_plugin_gmarketing_cli::product_scopes(
        tier, product
    )))
}

fn object_accepted(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["root", "unique"]).map_err(|e| invalid(&e.to_string()))?;
    let root = bool_field(v, "root")?;
    let unique = bool_field(v, "unique")?;
    let input = match (root, unique) {
        (true, true) => r#"{"a":[{"x":1}]}"#,
        (true, false) => r#"{"a":[{"x":1,"x":2}]}"#,
        (false, true) => "[]",
        (false, false) => r#"[{"x":1,"x":2}]"#,
    };
    Ok(json!(
        noko_plugin_gmarketing_read::json::parse_object(input).is_ok()
    ))
}
fn removal(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(
        v,
        &[
            "tier",
            "action",
            "valid",
            "customerConfirmed",
            "resourceConfirmed",
        ],
    )
    .map_err(|e| invalid(&e.to_string()))?;
    let tier = variant(&v["tier"])?;
    if !["reader", "writer", "deleter", "admin"].contains(&tier) {
        return Err(invalid("tier"));
    }
    let action = match variant(&v["action"])? {
        "plan" => Action::Plan,
        "validate" => Action::Validate,
        "apply" => Action::Apply,
        _ => return Err(invalid("action")),
    };
    let resource = if bool_field(v, "valid")? {
        "customers/123/campaigns/456"
    } else {
        "customers/other/campaigns/456"
    };
    let customer_confirm = if bool_field(v, "customerConfirmed")? {
        Some("123")
    } else {
        None
    };
    let resource_confirm = if bool_field(v, "resourceConfirmed")? {
        Some(resource)
    } else {
        None
    };
    Ok(json!(
        tier == "deleter"
            && noko_plugin_gmarketing_remove::check_removal(
                action,
                "123",
                resource,
                customer_confirm,
                resource_confirm
            )
            .is_ok()
    ))
}

fn read_request(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gmarketing_read::requests::{ReadOperation, build_request};
    crate::canon::exact_keys(v, &["op", "developerTokenPresent"])
        .map_err(|e| invalid(&e.to_string()))?;
    let body = json!({});
    let op = match variant(&v["op"])? {
        "adsGet" => ReadOperation::AdsAccessibleCustomers,
        "adsSearch" => ReadOperation::AdsSearch {
            customer: "123",
            query: "SELECT customer.id FROM customer",
        },
        "adsKeywordIdeas" => ReadOperation::AdsKeywordIdeas {
            customer: "123",
            body,
        },
        "adSenseGet" => ReadOperation::AdSenseAccounts,
        "adMobGet" => ReadOperation::AdMobAccounts,
        "adMobReport" => ReadOperation::AdMobMediationReport {
            account: "123",
            body,
            beta: false,
        },
        "analyticsGet" => ReadOperation::AnalyticsMetadata { property: "123" },
        "analyticsReport" => ReadOperation::AnalyticsRunReport {
            property: "123",
            body,
        },
        "searchConsoleGet" => ReadOperation::SearchConsoleSites,
        "searchConsoleQuery" => ReadOperation::SearchConsoleSearchAnalytics { site: "site", body },
        _ => return Err(invalid("op")),
    };
    let dev = if bool_field(v, "developerTokenPresent")? {
        Some("developer")
    } else {
        None
    };
    Ok(match build_request(op, "token", dev) {
        Ok(request) => json!([request.method().as_str(), request.uri().to_string()]),
        Err(_) => Value::Null,
    })
}

fn json_fixture(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["input"]).map_err(|e| invalid(&e.to_string()))?;
    let input = v["input"].as_str().ok_or_else(|| invalid("input"))?;
    const FIXTURES: &[&str] = &[
        r#"{}"#,
        r#"{"a":[{"x":1}]}"#,
        r#"{"a":1,"b":2}"#,
        r#"{"a":1,"a":2}"#,
        r#"{"a":[{"x":1,"x":2}]}"#,
        r#"{} {}"#,
        r#"[]"#,
    ];
    if !FIXTURES.contains(&input) {
        return Err(AdapterError::Domain("JSON fixture domain".into()));
    }
    Ok(json!(
        noko_plugin_gmarketing_read::json::parse_object(input).is_ok()
    ))
}

fn link_calls(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gmarketing_admin::execute::{LinkExecutor, link};
    use std::{
        future::Future,
        pin::Pin,
        sync::Mutex,
        task::{Context, Poll, Waker},
    };
    crate::canon::exact_keys(v, &["action", "failAt"]).map_err(|e| invalid(&e.to_string()))?;
    let action = match variant(&v["action"])? {
        "plan" => Action::Plan,
        "validate" => Action::Validate,
        "apply" => Action::Apply,
        _ => return Err(invalid("action")),
    };
    let fail_at = v["failAt"].as_str().ok_or_else(|| invalid("failAt"))?;
    struct Executor<'a> {
        fail_at: &'a str,
        calls: Mutex<Vec<&'static str>>,
    }
    impl LinkExecutor for Executor<'_> {
        type Error = std::io::Error;
        fn manager(&self) -> &str {
            "1"
        }
        fn client(&self) -> &str {
            "2"
        }
        fn execute<'a>(
            &'a self,
            step: LinkStep,
            _: bool,
        ) -> Pin<Box<dyn Future<Output = Result<(), Self::Error>> + Send + 'a>> {
            Box::pin(async move {
                let name = match step {
                    LinkStep::Invite => "invite",
                    LinkStep::Lookup => "lookup",
                    LinkStep::Accept => "accept",
                };
                self.calls
                    .lock()
                    .map_err(|_| std::io::Error::other("lock"))?
                    .push(name);
                if name == self.fail_at {
                    Err(std::io::Error::other("synthetic failure"))
                } else {
                    Ok(())
                }
            })
        }
    }
    let executor = Executor {
        fail_at,
        calls: Mutex::new(Vec::new()),
    };
    let mut progress = LinkProgress::default();
    let mut future = Box::pin(link(
        &executor,
        action,
        "1",
        "2",
        Some("1"),
        Some("2"),
        &mut progress,
    ));
    if matches!(
        future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop())),
        Poll::Pending
    ) {
        return Err(AdapterError::Rust("unexpected pending mock".into()));
    }
    drop(future);
    let calls = executor
        .calls
        .into_inner()
        .map_err(|_| AdapterError::Rust("lock".into()))?;
    Ok(json!(calls))
}

#[derive(Default)]
struct MockAds(std::sync::Mutex<Vec<bool>>);
impl noko_plugin_gmarketing_core::ads::AdsTransport for MockAds {
    fn post<'a>(
        &'a self,
        _: &'a str,
        _: &'a str,
        body: Value,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<Value, noko_plugin_gmarketing_core::ads::AdsError>,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            if let Ok(mut calls) = self.0.lock() {
                calls.push(body["validateOnly"].as_bool().unwrap_or(false));
            }
            Ok(body)
        })
    }
}
fn action(v: &Value) -> Result<Action, AdapterError> {
    match variant(v)? {
        "plan" => Ok(Action::Plan),
        "validate" => Ok(Action::Validate),
        "apply" => Ok(Action::Apply),
        _ => Err(invalid("action")),
    }
}
fn ready<F: std::future::Future>(future: F) -> Result<F::Output, AdapterError> {
    use std::task::{Context, Poll, Waker};
    let mut future = Box::pin(future);
    match future
        .as_mut()
        .poll(&mut Context::from_waker(Waker::noop()))
    {
        Poll::Ready(v) => Ok(v),
        Poll::Pending => Err(AdapterError::Rust("unexpected pending mock".into())),
    }
}
fn campaign_trace(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gmarketing_write::campaign::{Campaign, campaign};
    crate::canon::exact_keys(v, &["action", "budget", "confirmed"])
        .map_err(|e| invalid(&e.to_string()))?;
    let action = action(&v["action"])?;
    let budget = crate::canon::decode_u64(&v["budget"]).map_err(|e| invalid(&e.to_string()))?;
    let confirmation = if bool_field(v, "confirmed")? {
        Some("123")
    } else {
        None
    };
    let mock = MockAds::default();
    let input = Campaign {
        customer: "123",
        name: "test",
        budget_micros: budget,
    };
    let success = ready(campaign(&mock, action, &input, confirmation))?.is_ok();
    let calls = mock
        .0
        .into_inner()
        .map_err(|_| AdapterError::Rust("lock".into()))?;
    Ok(json!([success, calls]))
}
fn removal_trace(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gmarketing_remove::mutation::{Collection, remove};
    crate::canon::exact_keys(v, &["action", "confirmed"]).map_err(|e| invalid(&e.to_string()))?;
    let action = action(&v["action"])?;
    let confirmed = bool_field(v, "confirmed")?;
    let resource = "customers/123/campaigns/456";
    let customer_confirm = if confirmed { Some("123") } else { None };
    let resource_confirm = if confirmed { Some(resource) } else { None };
    let mock = MockAds::default();
    let success = ready(remove(
        &mock,
        action,
        Collection::Campaigns,
        "123",
        resource,
        customer_confirm,
        resource_confirm,
    ))?
    .is_ok();
    let calls = mock
        .0
        .into_inner()
        .map_err(|_| AdapterError::Rust("lock".into()))?;
    Ok(json!([success, calls]))
}

fn fixture_name(v: &Value) -> Result<&str, AdapterError> {
    crate::canon::exact_keys(v, &["fixture"]).map_err(|e| invalid(&e.to_string()))?;
    v["fixture"].as_str().ok_or_else(|| invalid("fixture"))
}
fn flags_fixture(v: &Value) -> Result<Value, AdapterError> {
    let args: &[&str] = match fixture_name(v)? {
        "empty" => &[],
        "inline" => &["--product=google-ads"],
        "noBrowser" => &["--no-browser"],
        "scope" => &["--scope", "cloud"],
        "duplicate" => &["--product=a", "--product=b"],
        "missing" => &["--product"],
        "invalid" => &["--no-browser=true"],
        "positional" => &["value"],
        _ => return Err(AdapterError::Domain("flags fixture domain".into())),
    };
    let args: Vec<String> = args.iter().map(|x| (*x).to_owned()).collect();
    Ok(json!(
        noko_plugin_gmarketing_cli::parse_flags(&args).is_ok()
    ))
}
fn profiles_fixture(v: &Value) -> Result<Value, AdapterError> {
    let input = match fixture_name(v)? {
        "valid" => "[[profiles]]\nid='a'\nproduct='adsense'\ntoken_path='token'\n",
        "adsValid" => {
            "[[profiles]]\nid='a'\nproduct='google-ads'\ntoken_path='token'\ndeveloper_token='dev'\n"
        }
        "duplicate" => {
            "[[profiles]]\nid='a'\nproduct='adsense'\ntoken_path='a'\n[[profiles]]\nid='A'\nproduct='adsense'\ntoken_path='b'\n"
        }
        "collision" => "[[profiles]]\nid='a'\nproduct='adsense'\ntoken_path='./config.toml'\n",
        "adsMissing" => "[[profiles]]\nid='a'\nproduct='google-ads'\ntoken_path='token'\n",
        "unknown" => "[[profiles]]\nid='a'\nproduct='adsense'\ntoken_path='token'\nunknown=true\n",
        _ => return Err(AdapterError::Domain("profiles fixture domain".into())),
    };
    Ok(json!(
        noko_plugin_gmarketing_core::config::parse_profiles(
            input,
            std::path::Path::new("/tmp/config.toml")
        )
        .is_ok()
    ))
}

fn string_list(v: &Value, key: &str) -> Result<Vec<String>, AdapterError> {
    v[key]
        .as_array()
        .ok_or_else(|| invalid(key))?
        .iter()
        .map(|x| x.as_str().map(str::to_owned).ok_or_else(|| invalid(key)))
        .collect()
}
fn flags_allowed(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["args", "allowed"]).map_err(|e| invalid(&e.to_string()))?;
    let args = string_list(v, "args")?;
    let allowed = string_list(v, "allowed")?;
    let refs: Vec<&str> = allowed.iter().map(String::as_str).collect();
    Ok(json!(
        noko_plugin_gmarketing_cli::parse_flags(&args)
            .is_ok_and(|flags| noko_plugin_gmarketing_cli::check_allowed(&flags, &refs).is_ok())
    ))
}
fn profiles_allowed(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["id", "second", "ads", "developer", "collision"])
        .map_err(|e| invalid(&e.to_string()))?;
    let id = v["id"].as_str().ok_or_else(|| invalid("id"))?;
    let second = if v["second"].is_null() {
        None
    } else {
        Some(v["second"].as_str().ok_or_else(|| invalid("second"))?)
    };
    if !id
        .chars()
        .chain(second.into_iter().flat_map(str::chars))
        .all(|c| c.is_ascii_alphanumeric() || c == ' ')
    {
        return Err(AdapterError::Domain(
            "ASCII alphanumeric profile IDs".into(),
        ));
    }
    let ads = bool_field(v, "ads")?;
    let developer = bool_field(v, "developer")?;
    let collision = bool_field(v, "collision")?;
    let product = if ads { "google-ads" } else { "adsense" };
    let path = if collision { "./config.toml" } else { "token1" };
    let developer_line = if developer {
        "developer_token='dev'\n"
    } else {
        ""
    };
    let mut input = format!(
        "[[profiles]]\nid='{id}'\nproduct='{product}'\ntoken_path='{path}'\n{developer_line}"
    );
    if let Some(next) = second {
        input.push_str(&format!(
            "[[profiles]]\nid='{next}'\nproduct='adsense'\ntoken_path='token2'\n"
        ));
    }
    Ok(json!(
        noko_plugin_gmarketing_core::config::parse_profiles(
            &input,
            std::path::Path::new("/tmp/config.toml")
        )
        .is_ok()
    ))
}
