use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_httpx::{
    Attempt, DispatchFailure, DispatchTracker, ErrInfo, Event, Outcome, Stage, WriteRetryDecision,
};
use serde_json::{Value, json};

macro_rules! direct {
    ($name:literal, $call:ident) => {
        AdapterEntry {
            module: "Foundation.Httpx",
            function: $name,
            kind: AdapterKind::Direct { call: $call },
        }
    };
}
macro_rules! helper {
    ($name:literal, $covered:literal) => {
        AdapterEntry {
            module: "Foundation.Httpx",
            function: $name,
            kind: AdapterKind::Exempt(Exemption::ModelHelper {
                covered_by: $covered,
            }),
        }
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    helper!("fallbackStage", "classify"),
    direct!("Failure.outcome", outcome),
    direct!("Failure.notDispatched", not_dispatched),
    direct!("writeRetryDecision", retry),
    direct!("Tracker.step", step),
    direct!("Tracker.run", run),
    direct!("classify", classify),
    AdapterEntry {
        module: "Foundation.Httpx",
        function: "stripRedirectHeaders",
        kind: AdapterKind::Relational {
            call: strip,
            relation: equal,
            why: "HTTP headers use valid lowercase names and unique fields, allowing the Lean list and Rust header map to be compared",
        },
    },
    AdapterEntry {
        module: "Foundation.Httpx",
        function: "refuseRedirects",
        kind: AdapterKind::Relational {
            call: refuse,
            relation: equal,
            why: "HTTP headers use valid lowercase names and unique fields; redirect URLs use lowercase ASCII hosts without ports and refusal reasons are projected to refuse",
        },
    },
    AdapterEntry {
        module: "Foundation.Httpx",
        function: "followRedirects",
        kind: AdapterKind::Relational {
            call: follow,
            relation: equal,
            why: "HTTP headers use valid lowercase names and unique fields; redirect URLs use lowercase ASCII hosts without ports and refusal reasons are projected to refuse",
        },
    },
    AdapterEntry {
        module: "Foundation.Httpx",
        function: "allowHosts",
        kind: AdapterKind::Relational {
            call: hosts,
            relation: equal,
            why: "HTTP headers use valid lowercase names and unique fields; redirect URLs use lowercase ASCII hosts without ports and refusal reasons are projected to refuse",
        },
    },
    helper!("Stage.rank", "Stage.max"),
    direct!("Stage.max", max),
    direct!("minStage", min),
    helper!("hookStage", "Tracker.step"),
    helper!("updateFailureEvidence", "Tracker.step"),
];
fn get<'a>(v: &'a Value, key: &str) -> Result<&'a Value, AdapterError> {
    v.get(key).ok_or_else(|| AdapterError::Decode(key.into()))
}
fn boolean(v: &Value, key: &str) -> Result<bool, AdapterError> {
    get(v, key)?
        .as_bool()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn stage(v: &Value) -> Result<Stage, AdapterError> {
    match v.as_str() {
        Some("none") => Ok(Stage::None),
        Some("dns") => Ok(Stage::Dns),
        Some("connect") => Ok(Stage::Connect),
        Some("tls") => Ok(Stage::Tls),
        Some("requestWriting") => Ok(Stage::RequestWriting),
        Some("requestWritten") => Ok(Stage::RequestWritten),
        Some("response") => Ok(Stage::Response),
        _ => Err(AdapterError::Decode("stage".into())),
    }
}
fn stage_name(s: Stage) -> &'static str {
    match s {
        Stage::None => "none",
        Stage::Dns => "dns",
        Stage::Connect => "connect",
        Stage::Tls => "tls",
        Stage::RequestWriting => "requestWriting",
        Stage::RequestWritten => "requestWritten",
        Stage::Response => "response",
    }
}
fn status(v: &Value) -> Result<Option<u16>, AdapterError> {
    if v.is_null() {
        return Ok(None);
    }
    let n = v
        .as_str()
        .and_then(|s| s.parse::<u16>().ok())
        .ok_or_else(|| AdapterError::Decode("status".into()))?;
    Ok(Some(n))
}
fn failure(v: &Value) -> Result<DispatchFailure, AdapterError> {
    Ok(DispatchFailure {
        stage: stage(get(v, "stage")?)?,
        last_stage: stage(get(v, "lastStage")?)?,
        bytes_written: boolean(v, "bytesWritten")?,
        reused_conn: boolean(v, "reused")?,
        status: status(get(v, "status")?)?,
    })
}
fn failure_value(f: DispatchFailure) -> Value {
    json!({"stage":stage_name(f.stage),"lastStage":stage_name(f.last_stage),"bytesWritten":f.bytes_written,"reused":f.reused_conn,"status":f.status.map(|s| s.to_string())})
}
fn tracker(v: &Value) -> Result<DispatchTracker, AdapterError> {
    let cur = get(v, "cur")?;
    Ok(DispatchTracker {
        cur: Attempt {
            stage: stage(get(cur, "stage")?)?,
            reused: boolean(cur, "reused")?,
        },
        best_stage: stage(get(v, "best")?)?,
        pre_canceled: boolean(v, "preCanceled")?,
        observer_attached: boolean(v, "observerAttached")?,
        ever_handed_over: boolean(v, "everHandedOver")?,
        pre_handoff_failure_observed: boolean(v, "preHandoffFailureObserved")?,
        https: boolean(v, "https")?,
    })
}
fn tracker_value(t: &DispatchTracker) -> Value {
    json!({"cur":{"stage":stage_name(t.cur.stage),"reused":t.cur.reused},"best":stage_name(t.best_stage),"preCanceled":t.pre_canceled,"observerAttached":t.observer_attached,"everHandedOver":t.ever_handed_over,"preHandoffFailureObserved":t.pre_handoff_failure_observed,"https":t.https})
}
fn event(v: &Value) -> Result<Event, AdapterError> {
    match get(v, "kind")?.as_str() {
        Some("attemptStart") => Ok(Event::AttemptStart),
        Some("dnsStart") => Ok(Event::DnsStart),
        Some("dnsDone") => Ok(Event::DnsDone(boolean(v, "ok")?)),
        Some("connectStart") => Ok(Event::ConnectStart),
        Some("connectDone") => Ok(Event::ConnectDone(boolean(v, "ok")?)),
        Some("tlsStart") => Ok(Event::TlsStart),
        Some("tlsDone") => Ok(Event::TlsDone),
        Some("tlsFailed") => Ok(Event::TlsFailed),
        Some("connHandedOver") => Ok(Event::ConnHandedOver(boolean(v, "reused")?)),
        Some("wroteHeaders") => Ok(Event::WroteHeaders),
        Some("wroteRequest") => Ok(Event::WroteRequest(boolean(v, "ok")?)),
        Some("gotFirstResponseByte") => Ok(Event::GotFirstResponseByte),
        _ => Err(AdapterError::Decode("event".into())),
    }
}
fn outcome(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(match failure(get(v, "f")?)?.outcome() {
        Outcome::NotDispatched => "notDispatched",
        Outcome::Rejected => "rejected",
        Outcome::Unknown => "unknown",
    }))
}
fn not_dispatched(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(failure(get(v, "f")?)?.not_dispatched()))
}
fn retry(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        match failure(get(v, "f")?)?.write_retry_decision(boolean(v, "safeMethod")?) {
            WriteRetryDecision::Retry => "retry",
            WriteRetryDecision::Stop => "stop",
            WriteRetryDecision::Unknown => "unknown",
        }
    ))
}
fn step(v: &Value) -> Result<Value, AdapterError> {
    let mut t = tracker(get(v, "t")?)?;
    t.step(event(get(v, "e")?)?);
    Ok(tracker_value(&t))
}
fn run(v: &Value) -> Result<Value, AdapterError> {
    let mut t = tracker(get(v, "t")?)?;
    let events = get(v, "events")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("events".into()))?
        .iter()
        .map(event)
        .collect::<Result<Vec<_>, _>>()?;
    t.run(events);
    Ok(tracker_value(&t))
}
fn classify(v: &Value) -> Result<Value, AdapterError> {
    let t = tracker(get(v, "t")?)?;
    let e = get(v, "err")?;
    let err = if e.is_null() {
        None
    } else {
        Some(ErrInfo {
            is_context: boolean(e, "isContext")?,
            is_dns: boolean(e, "isDNS")?,
        })
    };
    Ok(failure_value(t.classify(status(get(v, "resp")?)?, err)))
}
fn max(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(stage_name(
        stage(get(v, "a")?)?.max(stage(get(v, "b")?)?)
    )))
}
fn min(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(stage_name(
        stage(get(v, "a")?)?.min(stage(get(v, "b")?)?)
    )))
}

fn equal(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}
fn strip(v: &Value) -> Result<Value, AdapterError> {
    let sensitive = get(v, "sensitive")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("sensitive".into()))?
        .iter()
        .map(|s| {
            s.as_str()
                .ok_or_else(|| AdapterError::Decode("sensitive".into()))?
                .parse()
                .map_err(|_| AdapterError::Decode("header name".into()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let pairs = pairs(get(v, "headers")?)?;
    let headers = pairs
        .iter()
        .map(|(k, v)| {
            Ok((
                k.parse()
                    .map_err(|_| AdapterError::Decode("header name".into()))?,
                v.parse()
                    .map_err(|_| AdapterError::Decode("header value".into()))?,
            ))
        })
        .collect::<Result<_, AdapterError>>()?;
    let result = noko_httpx::strip_redirect_headers(&headers, &sensitive);
    Ok(json!(
        pairs
            .iter()
            .filter(|(k, _)| result.contains_key(k.as_str()))
            .collect::<Vec<_>>()
    ))
}
fn refuse(v: &Value) -> Result<Value, AdapterError> {
    redirect(v, 0)
}
fn follow(v: &Value) -> Result<Value, AdapterError> {
    redirect(v, 1)
}
fn hosts(v: &Value) -> Result<Value, AdapterError> {
    redirect(v, 2)
}
fn redirect(v: &Value, mode: u8) -> Result<Value, AdapterError> {
    use noko_httpx::{
        RedirectDecision, RedirectPolicy, RedirectRequest, RedirectRules, evaluate_redirect,
    };
    let req = get(v, "req")?;
    let host = |key| -> Result<&str, AdapterError> {
        get(req, key)?
            .as_str()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let origin = format!("https://{}/", host("originHost")?)
        .parse()
        .map_err(|_| AdapterError::Decode("origin".into()))?;
    let target = format!(
        "{}://{}{}/",
        host("scheme")?,
        if boolean(req, "hasUserinfo")? {
            "user@"
        } else {
            ""
        },
        host("targetHost")?
    )
    .parse()
    .map_err(|_| AdapterError::Decode("target".into()))?;
    let code = get(req, "status")?
        .as_str()
        .and_then(|s| s.parse::<u16>().ok())
        .ok_or_else(|| AdapterError::Decode("status".into()))?;
    let status = code
        .try_into()
        .map_err(|_| AdapterError::Domain("invalid HTTP status".into()))?;
    let hop_count = get(req, "hopCount")?
        .as_str()
        .and_then(|s| s.parse::<usize>().ok())
        .ok_or_else(|| AdapterError::Decode("hopCount".into()))?;
    let pairs = pairs(get(req, "headers")?)?;
    let headers = pairs
        .iter()
        .map(|(k, v)| {
            Ok((
                k.parse()
                    .map_err(|_| AdapterError::Decode("header name".into()))?,
                v.parse()
                    .map_err(|_| AdapterError::Decode("header value".into()))?,
            ))
        })
        .collect::<Result<_, AdapterError>>()?;
    let list = |v: &Value, key: &str| -> Result<Vec<String>, AdapterError> {
        get(v, key)?
            .as_array()
            .ok_or_else(|| AdapterError::Decode(key.into()))?
            .iter()
            .map(|s| {
                s.as_str()
                    .map(str::to_owned)
                    .ok_or_else(|| AdapterError::Decode(key.into()))
            })
            .collect()
    };
    let policy = match mode {
        0 => RedirectPolicy::RefuseRedirects,
        2 => RedirectPolicy::AllowHosts(list(v, "hosts")?),
        _ => {
            let r = get(v, "rules")?;
            let sensitive_headers = list(r, "sensitiveHeaders")?
                .iter()
                .map(|s| {
                    s.parse()
                        .map_err(|_| AdapterError::Decode("header name".into()))
                })
                .collect::<Result<Vec<_>, _>>()?;
            RedirectPolicy::Follow(RedirectRules {
                hosts: list(r, "hosts")?,
                same_host_only: boolean(r, "sameHostOnly")?,
                keep_credentials_on_same_host: boolean(r, "keepCredentialsOnSameHost")?,
                resend_body: boolean(r, "resendBody")?,
                sensitive_headers,
                max_redirects: get(r, "maxRedirects")?
                    .as_str()
                    .and_then(|s| s.parse().ok())
                    .ok_or_else(|| AdapterError::Decode("maxRedirects".into()))?,
            })
        }
    };
    let result = evaluate_redirect(
        &policy,
        &RedirectRequest {
            origin: &origin,
            target: &target,
            status,
            carries_body: boolean(req, "carriesBody")?,
            hop_count,
            headers: &headers,
        },
    );
    Ok(match result {
        RedirectDecision::Refuse(_) => json!({"kind":"refuse"}),
        RedirectDecision::Follow(h) => {
            json!({"kind":"follow","headers":pairs.iter().filter(|(k,_)| h.contains_key(k.as_str())).collect::<Vec<_>>()})
        }
    })
}

fn pairs(v: &Value) -> Result<Vec<(String, String)>, AdapterError> {
    v.as_array()
        .ok_or_else(|| AdapterError::Decode("headers".into()))?
        .iter()
        .map(|p| {
            let a = p
                .as_array()
                .filter(|a| a.len() == 2)
                .ok_or_else(|| AdapterError::Decode("header pair".into()))?;
            Ok((
                a[0].as_str()
                    .ok_or_else(|| AdapterError::Decode("header name".into()))?
                    .to_owned(),
                a[1].as_str()
                    .ok_or_else(|| AdapterError::Decode("header value".into()))?
                    .to_owned(),
            ))
        })
        .collect()
}
