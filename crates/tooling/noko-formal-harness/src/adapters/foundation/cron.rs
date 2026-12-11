use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use chrono::{DateTime, Datelike, TimeZone, Utc};
use noko_cron::{Schedule, expression_every};
use serde_json::{Value, json};

macro_rules! entry {
    ($name:literal, $kind:expr) => {
        AdapterEntry {
            module: "Foundation.Cron",
            function: $name,
            kind: $kind,
        }
    };
}
macro_rules! helper {
    ($name:literal) => {
        entry!(
            $name,
            AdapterKind::Exempt(Exemption::ModelHelper {
                covered_by: "previousOccurrence"
            })
        )
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    helper!("searchDown"),
    entry!(
        "previousOccurrence",
        AdapterKind::Relational {
            call: previous,
            relation: equal,
            why: "Rust searches its nine-year horizon; filter the result by the supplied lower cutoff"
        }
    ),
    entry!(
        "matches",
        AdapterKind::Relational {
            call: matches,
            relation: equal,
            why: "Construct a parseable schedule and a real UTC local datetime"
        }
    ),
    helper!("minCandidateSec"),
    helper!("maxCandidateSec"),
    entry!(
        "everyModulus",
        AdapterKind::Relational {
            call: modulus,
            relation: equal,
            why: "Find the greatest accepted every shorthand divisor"
        }
    ),
    entry!(
        "validateEvery",
        AdapterKind::Relational {
            call: validate,
            relation: equal,
            why: "Compare every shorthand acceptance"
        }
    ),
    helper!("nineAM"),
    helper!("utcProjection"),
    helper!("fixedOffsetProjection"),
    entry!(
        "maximumCatchUpSeconds",
        AdapterKind::Direct { call: maximum }
    ),
    entry!("searchHorizonYears", AdapterKind::Direct { call: horizon }),
    entry!(
        "normalizeDow",
        AdapterKind::KnownDivergence {
            call: normalize,
            relation: rejected_weekday,
            finding: "P9-DIV-FOUNDATION-CRON-NORMALIZE: Rust rejects weekdays above 7 while Lean normalizes all natural numbers; the shared u64::MAX example records this difference",
            applies: unsupported_weekday
        }
    ),
];
fn equal(_: &Value, a: &Value, b: &Value) -> bool {
    a == b
}
fn err(s: &str) -> AdapterError {
    AdapterError::Decode(s.into())
}
fn nat(v: &Value, k: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(v.get(k).ok_or_else(|| err(k))?).map_err(|_| err(k))
}
fn int(v: &Value, k: &str) -> Result<i64, AdapterError> {
    crate::canon::decode_i64(v.get(k).ok_or_else(|| err(k))?).map_err(|_| err(k))
}
fn maximum(_: &Value) -> Result<Value, AdapterError> {
    Ok(json!(noko_cron::MAXIMUM_CATCH_UP_SECONDS.to_string()))
}
fn horizon(_: &Value) -> Result<Value, AdapterError> {
    Ok(json!(noko_cron::SEARCH_HORIZON_YEARS.to_string()))
}
fn unit(v: &Value) -> Result<&str, AdapterError> {
    match v.get("unit").and_then(Value::as_str) {
        Some("seconds") => Ok("s"),
        Some("minutes") => Ok("m"),
        Some("hours") => Ok("h"),
        _ => Err(err("unit")),
    }
}
fn validate(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        expression_every(&format!("{}{}", nat(v, "n")?, unit(v)?)).is_ok()
    ))
}
fn modulus(v: &Value) -> Result<Value, AdapterError> {
    let u = unit(v)?;
    let n = (1..=60)
        .rev()
        .find(|n| expression_every(&format!("{n}{u}")).is_ok())
        .ok_or_else(|| err("unit"))?;
    Ok(json!(n.to_string()))
}
fn unsupported_weekday(v: &Value) -> bool {
    nat(v, "d").is_ok_and(|d| d > 7)
}
fn rejected_weekday(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == &json!({"rejected": true}) && expected.as_str().is_some()
}
fn normalize(v: &Value) -> Result<Value, AdapterError> {
    let d = nat(v, "d")?;
    let s = match Schedule::parse(&format!("0 0 0 * * {d}")) {
        Ok(schedule) => schedule,
        Err(_) => return Ok(json!({"rejected": true})),
    };
    for day in 0..7 {
        let dt = DateTime::from_timestamp(day * 86400 + 259200, 0).ok_or_else(|| err("date"))?;
        if s.matches(dt.with_timezone(&"UTC".parse().map_err(|_| err("zone"))?)) {
            return Ok(json!(day.to_string()));
        }
    }
    Err(err("weekday"))
}
fn schedule(v: &Value) -> Result<Schedule, AdapterError> {
    let mut parts = Vec::new();
    for (key, restricted) in [
        ("seconds", true),
        ("minutes", true),
        ("hours", true),
        (
            "daysOfMonth",
            v.get("domRestricted")
                .and_then(Value::as_bool)
                .ok_or_else(|| err("domRestricted"))?,
        ),
        ("months", true),
        (
            "daysOfWeek",
            v.get("dowRestricted")
                .and_then(Value::as_bool)
                .ok_or_else(|| err("dowRestricted"))?,
        ),
    ] {
        let values = v
            .get(key)
            .and_then(Value::as_array)
            .ok_or_else(|| err(key))?;
        if !restricted {
            parts.push("*".to_string());
            continue;
        }
        let values = values
            .iter()
            .map(|x| {
                crate::canon::decode_u64(x)
                    .map(|n| n.to_string())
                    .map_err(|_| err(key))
            })
            .collect::<Result<Vec<_>, _>>()?;
        let values = if key == "months" || key == "daysOfMonth" {
            values
                .into_iter()
                .filter(|value| value != "0")
                .collect::<Vec<_>>()
        } else {
            values
        };
        parts.push(values.join(","));
    }
    Schedule::parse(&parts.join(" "))
        .map_err(|_| AdapterError::Domain("schedule must be parseable".into()))
}
fn matches(v: &Value) -> Result<Value, AdapterError> {
    let s = schedule(v.get("sched").ok_or_else(|| err("sched"))?)?;
    let d = v.get("dt").ok_or_else(|| err("dt"))?;
    let day = u32::try_from(nat(d, "dayOfMonth")?).map_err(|_| err("day"))?;
    let month = u32::try_from(nat(d, "month")?).map_err(|_| err("month"))?;
    let h = u32::try_from(nat(d, "hour")?).map_err(|_| err("hour"))?;
    let m = u32::try_from(nat(d, "minute")?).map_err(|_| err("minute"))?;
    let sec = u32::try_from(nat(d, "second")?).map_err(|_| err("second"))?;
    let dt = (1970..=2030)
        .find_map(|y| {
            Utc.with_ymd_and_hms(y, month, day, h, m, sec)
                .single()
                .filter(|t| {
                    u64::from(t.weekday().num_days_from_sunday())
                        == nat(d, "dayOfWeek").unwrap_or(u64::MAX)
                })
        })
        .ok_or_else(|| AdapterError::Domain("invalid local date".into()))?;
    Ok(json!(s.matches(
        dt.with_timezone(&"UTC".parse().map_err(|_| err("zone"))?)
    )))
}
fn cutoff(v: &Value) -> Result<DateTime<Utc>, AdapterError> {
    let n = u32::try_from(nat(v, "subsecNanos")?).map_err(|_| err("nanos"))?;
    DateTime::from_timestamp(int(v, "epochSec")?, n).ok_or_else(|| err("cutoff"))
}
fn previous(v: &Value) -> Result<Value, AdapterError> {
    let s = schedule(v.get("sched").ok_or_else(|| err("sched"))?)?;
    let before = cutoff(v.get("before").ok_or_else(|| err("before"))?)?;
    let lower = cutoff(v.get("lower").ok_or_else(|| err("lower"))?)?;
    if before.signed_duration_since(lower).num_seconds() > 1_048_576 {
        return Err(AdapterError::Domain("window".into()));
    }
    let p = v.get("projection").ok_or_else(|| err("projection"))?;
    let name = match p.get("kind").and_then(Value::as_str) {
        Some("utc") => "UTC".to_string(),
        Some("fixedOffset") => {
            let offset = int(p.get("fields").ok_or_else(|| err("fields"))?, "offsetSec")?;
            if offset % 3600 != 0 || !(-43200..=43200).contains(&offset) {
                return Err(AdapterError::Domain(
                    "fixed offset must be whole hours".into(),
                ));
            }
            if offset == 0 {
                "UTC".to_string()
            } else {
                format!(
                    "Etc/GMT{}{n}",
                    if offset > 0 { "-" } else { "+" },
                    n = offset.abs() / 3600
                )
            }
        }
        _ => return Err(err("projection")),
    };
    let result = s
        .previous_occurrence(before, name.parse().map_err(|_| err("zone"))?)
        .filter(|dt| *dt >= lower);
    Ok(result.map_or(Value::Null, |dt| json!(dt.timestamp().to_string())))
}

#[cfg(test)]
mod tests {
    #[test]
    fn replay_cron_vectors() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../testdata/formal/Foundation.Cron.jsonl");
        crate::vectors::replay_vectors(&path).expect("Cron vectors must replay");
    }
}
