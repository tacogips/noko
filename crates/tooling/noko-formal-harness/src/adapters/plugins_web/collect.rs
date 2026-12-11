use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_plugin_web_core::ssrf::{self, WebMode};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Web.Collect",
        function: "boundedSeenDateFixtures",
        kind: AdapterKind::Direct {
            call: bounded_seen_date_fixtures,
        },
    },
    AdapterEntry {
        module: "Plugins.Web.Collect",
        function: "checkRedirectCount",
        kind: AdapterKind::Direct {
            call: redirect_count,
        },
    },
    AdapterEntry {
        module: "Plugins.Web.Collect",
        function: "parseArgs",
        kind: AdapterKind::Direct { call: parse_args },
    },
    AdapterEntry {
        module: "Plugins.Web.Collect",
        function: "exitCode",
        kind: AdapterKind::Direct { call: exit_code },
    },
    AdapterEntry {
        module: "Plugins.Web.Collect",
        function: "authorize",
        kind: AdapterKind::Direct { call: authorize },
    },
    AdapterEntry {
        module: "Plugins.Web.Collect",
        function: "boundedSeenNoDates",
        kind: AdapterKind::Direct {
            call: bounded_seen_no_dates,
        },
    },
];

// Date fixtures cover equivalent RFC 3339 instants with distinct offsets.
fn bounded_seen_date_fixtures(v: &Value) -> Result<Value, AdapterError> {
    let keys = v["keys"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("keys".into()))?;
    let ranks = v["ranks"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("ranks".into()))?;
    if keys.len() != ranks.len() {
        return Err(AdapterError::Domain(
            "keys and ranks differ in length".into(),
        ));
    }
    let mut seen = serde_json::Map::new();
    for (index, (key, rank)) in keys.iter().zip(ranks).enumerate() {
        let key = key
            .as_str()
            .filter(|key| !key.is_empty() && key.bytes().all(|b| b.is_ascii_lowercase()))
            .ok_or_else(|| AdapterError::Domain("expected lowercase ASCII key".into()))?;
        let rank = crate::canon::decode_u64(rank)
            .map_err(|error| AdapterError::Decode(error.to_string()))?;
        let date = match rank {
            0 => None,
            1 => Some("1970-01-01T00:00:00Z"),
            2 => Some(
                [
                    "2020-01-01T00:00:00Z",
                    "2020-01-01T09:00:00+09:00",
                    "2019-12-31T19:00:00-05:00",
                ][index % 3],
            ),
            3 => Some("2021-01-01T00:00:00Z"),
            _ => return Err(AdapterError::Domain("unknown date fixture".into())),
        };
        let value = date.map_or_else(|| json!({}), |date| json!({"seen_at": date}));
        if seen.insert(key.to_owned(), value).is_some() {
            return Err(AdapterError::Domain("duplicate key".into()));
        }
    }
    let maximum = crate::canon::decode_u64(&v["maximum"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let maximum = usize::try_from(maximum)
        .map_err(|_| AdapterError::Domain("maximum exceeds platform range".into()))?;
    let mut state = serde_json::Map::from_iter([("seen".to_owned(), Value::Object(seen))]);
    noko_plugin_web_collect::formal_hooks::bounded_seen(&mut state, maximum);
    let remaining = state["seen"]
        .as_object()
        .ok_or_else(|| AdapterError::Rust("seen state is not an object".into()))?;
    let mut keys: Vec<_> = remaining.keys().collect();
    // Sort explicitly so the replay does not depend on serde_json map ordering
    // (preserve_order is unified in when GPUI crates share the build).
    keys.sort_unstable();
    Ok(json!(keys))
}

// Restrict replay to unique lowercase ASCII keys and entries without dates;
// dated ordering is a separate, currently unmodeled part of bounded_seen.
fn bounded_seen_no_dates(v: &Value) -> Result<Value, AdapterError> {
    let keys = v["keys"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("keys".into()))?;
    let mut seen = serde_json::Map::new();
    for key in keys {
        let key = key
            .as_str()
            .filter(|key| !key.is_empty() && key.bytes().all(|byte| byte.is_ascii_lowercase()))
            .ok_or_else(|| AdapterError::Domain("expected lowercase ASCII key".into()))?;
        if seen.insert(key.to_owned(), json!({})).is_some() {
            return Err(AdapterError::Domain("duplicate key".into()));
        }
    }
    let maximum = crate::canon::decode_u64(&v["maximum"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let maximum = usize::try_from(maximum)
        .map_err(|_| AdapterError::Domain("maximum exceeds platform range".into()))?;
    let mut state = serde_json::Map::from_iter([("seen".to_owned(), Value::Object(seen))]);
    noko_plugin_web_collect::formal_hooks::bounded_seen(&mut state, maximum);
    let remaining = state["seen"]
        .as_object()
        .ok_or_else(|| AdapterError::Rust("seen state is not an object".into()))?;
    let mut keys: Vec<_> = remaining.keys().collect();
    // Sort explicitly so the replay does not depend on serde_json map ordering
    // (preserve_order is unified in when GPUI crates share the build).
    keys.sort_unstable();
    Ok(json!(keys))
}

fn authorize(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_web_scrape::Backend;
    let backend = match v["backend"].as_str() {
        Some("http") => Backend::Http,
        Some("firecrawl") => Backend::Firecrawl,
        Some("zenrows") => Backend::Zenrows,
        Some("kitesurf") => Backend::Kitesurf,
        Some("playwright") => Backend::Playwright,
        Some("agentBrowser") => Backend::AgentBrowser,
        _ => return Err(AdapterError::Decode("backend".into())),
    };
    let workflow = v["workflow"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("workflow".into()))?;
    let allow_private = v["allowPrivate"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("allowPrivate".into()))?;
    let context = if workflow {
        ssrf::ExecContext::WorkflowPlugin
    } else {
        ssrf::ExecContext::StandaloneCli { allow_private }
    };
    Ok(json!(
        noko_plugin_web_scrape::authorize(backend, context, allow_private).is_ok()
    ))
}

fn redirect_count(v: &Value) -> Result<Value, AdapterError> {
    let mode = match v["mode"]["kind"].as_str() {
        Some("strictPublicWeb") => WebMode::StrictPublicWeb,
        Some("fetchHttp") => WebMode::FetchHttp,
        Some("fetchApiKeyed") => WebMode::FetchApiKeyed,
        Some("rest") => WebMode::Rest,
        _ => return Err(AdapterError::Decode("mode".into())),
    };
    let count =
        crate::canon::decode_u64(&v["count"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let count = usize::try_from(count)
        .map_err(|_| AdapterError::Domain("count exceeds platform range".into()))?;
    Ok(match ssrf::check_redirect_count(mode, count) {
        Ok(()) => json!({"kind":"ok","value":null}),
        Err(ssrf::SsrfPolicyError::RedirectRefused) => {
            json!({"kind":"error","error":{"kind":"redirectRefused","fields":{}}})
        }
        Err(ssrf::SsrfPolicyError::RedirectLimitExceeded) => {
            json!({"kind":"error","error":{"kind":"redirectLimitExceeded","fields":{}}})
        }
        Err(e) => return Err(AdapterError::Rust(format!("{e:?}"))),
    })
}

fn parse_args(v: &Value) -> Result<Value, AdapterError> {
    let args = v["args"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("args".into()))?
        .iter()
        .map(|v| {
            v.as_str()
                .map(str::to_owned)
                .ok_or_else(|| AdapterError::Decode("arg".into()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let kind = match noko_plugin_web_cli::parse_args(&args) {
        noko_plugin_web_cli::Command::Help => "help",
        noko_plugin_web_cli::Command::Version => "version",
        noko_plugin_web_cli::Command::Unsupported => "unsupported",
    };
    Ok(json!({"kind":kind,"fields":{}}))
}

fn exit_code(v: &Value) -> Result<Value, AdapterError> {
    let status =
        crate::canon::decode_u64(&v["status"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let status = u16::try_from(status)
        .ok()
        .and_then(|n| http::StatusCode::from_u16(n).ok())
        .ok_or_else(|| AdapterError::Domain("invalid HTTP status".into()))?;
    let fail = v["failOnHttpError"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("failOnHttpError".into()))?;
    Ok(json!(
        noko_plugin_web_rest::exit_code(status, fail).to_string()
    ))
}
