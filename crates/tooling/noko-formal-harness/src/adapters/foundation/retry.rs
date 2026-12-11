use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_retry::{Jitter, RetryPolicy, StopReason, Verdict};
use serde_json::{Value, json};
use std::{
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

macro_rules! direct {
    ($name:literal, $call:ident) => {
        AdapterEntry {
            module: "Foundation.Retry",
            function: $name,
            kind: AdapterKind::Direct { call: $call },
        }
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Foundation.Retry",
        function: "runLoop",
        kind: AdapterKind::Relational {
            call: run_loop,
            relation: stats_relation,
            why: "Compare RetryStats from attempt zero with sufficient fuel; zero_fuel_makes_no_request checks the model-only fuel boundary",
        },
    },
    AdapterEntry {
        module: "Foundation.Retry",
        function: "run",
        kind: AdapterKind::Relational {
            call: run,
            relation: stats_relation,
            why: "Compare RetryStats projection of a scripted execution",
        },
    },
    direct!("next", next),
    direct!("maxDurationMs", maximum),
    direct!("satAdd", add),
    AdapterEntry {
        module: "Foundation.Retry",
        function: "satMulPow2",
        kind: AdapterKind::Relational {
            call: mul,
            relation: equivalent_backoff,
            why: "Exponents above u32 are represented by 63 because both implementations saturate for every exponent at least 63",
        },
    },
    direct!("capDelay", cap),
    direct!("attempts", attempts),
    direct!("retryAfterDelay", retry_after),
    AdapterEntry {
        module: "Foundation.Retry",
        function: "backoff",
        kind: AdapterKind::Relational {
            call: backoff,
            relation: equivalent_backoff,
            why: "Attempts above u32 use a representable saturated exponent with the same deterministic jitter cycle",
        },
    },
];
fn get<'a>(v: &'a Value, key: &str) -> Result<&'a Value, AdapterError> {
    v.get(key).ok_or_else(|| AdapterError::Decode(key.into()))
}
fn nat(v: &Value, key: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(get(v, key)?).map_err(|_| AdapterError::Decode(key.into()))
}
fn small(v: &Value, key: &str) -> Result<u32, AdapterError> {
    u32::try_from(nat(v, key)?).map_err(|_| AdapterError::Domain(key.into()))
}
fn optional(v: &Value, key: &str) -> Result<Option<u64>, AdapterError> {
    if get(v, key)?.is_null() {
        Ok(None)
    } else {
        nat(v, key).map(Some)
    }
}
fn bool_field(v: &Value, key: &str) -> Result<bool, AdapterError> {
    get(v, key)?
        .as_bool()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn policy(v: &Value, j: Option<&Value>) -> Result<RetryPolicy, AdapterError> {
    let jitter = if let Some(j) = j {
        match get(j, "kind")?.as_str() {
            Some("none") => Jitter::None,
            Some("deterministic") => Jitter::Deterministic {
                fraction_bps: small(j, "fractionBps")?,
            },
            Some("uniform") => {
                let factor = small(j, "factorBps")?;
                Jitter::Uniform {
                    lo_bps: factor,
                    hi_bps: factor,
                    sample: Arc::new(|| 0.0),
                }
            }
            _ => return Err(AdapterError::Decode("jitter".into())),
        }
    } else {
        Jitter::None
    };
    Ok(RetryPolicy {
        max_attempts: small(v, "maxAttempts")?,
        base_delay: Duration::from_millis(nat(v, "baseMs")?),
        max_delay: optional(v, "maxDelayMs")?.map(Duration::from_millis),
        max_elapsed: optional(v, "maxElapsedMs")?.map(Duration::from_millis),
        max_exponent: small(v, "maxExponent")?,
        jitter,
    })
}
fn output(n: u64) -> Value {
    json!(n.to_string())
}
fn maximum(_: &Value) -> Result<Value, AdapterError> {
    Ok(output(noko_retry::MAX_DURATION_MS))
}
fn add(v: &Value) -> Result<Value, AdapterError> {
    Ok(output(noko_retry::sat_add_ms(nat(v, "a")?, nat(v, "b")?)))
}
fn mul(v: &Value) -> Result<Value, AdapterError> {
    Ok(output(noko_retry::sat_mul_pow2_ms(
        nat(v, "a")?,
        u32::try_from(nat(v, "b")?).unwrap_or(63),
    )))
}
fn cap(v: &Value) -> Result<Value, AdapterError> {
    Ok(output(noko_retry::cap_delay_ms(
        optional(v, "maxDelay")?,
        nat(v, "d")?,
    )))
}
fn attempts(v: &Value) -> Result<Value, AdapterError> {
    Ok(output(u64::from(policy(get(v, "p")?, None)?.attempts())))
}
fn retry_after(v: &Value) -> Result<Value, AdapterError> {
    Ok(output(
        policy(get(v, "p")?, None)?.retry_after_delay_ms(nat(v, "ra")?),
    ))
}
fn equivalent_backoff(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}
fn backoff(v: &Value) -> Result<Value, AdapterError> {
    let attempt = nat(v, "attempt")?;
    // For large attempts the exponent is already saturated, even when the policy
    // caps it, and only the attempt modulo three affects deterministic jitter.
    let representative = u32::try_from(attempt).unwrap_or_else(|_| {
        let offset = (u64::from(u32::MAX) % 3 + 3 - attempt % 3) % 3;
        u32::MAX - offset as u32
    });
    Ok(output(
        policy(get(v, "p")?, Some(get(v, "j")?))?.backoff_ms(representative),
    ))
}
fn next(v: &Value) -> Result<Value, AdapterError> {
    let p = policy(get(v, "p")?, Some(get(v, "j")?))?;
    let verdict = get(v, "verdict")?;
    let verdict = Verdict {
        retryable: bool_field(verdict, "retryable")?,
        retry_after: optional(verdict, "retryAfterMs")?.map(Duration::from_millis),
    };
    let (delay, reason) = p.next_ms(
        small(v, "attempt")?,
        bool_field(v, "idempotent")?,
        &verdict,
        nat(v, "elapsedMs")?,
    );
    let reason = match reason {
        StopReason::NotStarted => "notStarted",
        StopReason::NonRetryable => "nonRetryable",
        StopReason::RetryDisabled => "retryDisabled",
        StopReason::RetryExhausted => "retryExhausted",
        StopReason::MethodNotRetryable => "methodNotRetryable",
        StopReason::Canceled => "canceled",
        StopReason::Succeeded => "succeeded",
    };
    Ok(json!([delay.to_string(), reason]))
}

struct ScriptedClock(AtomicU64);
impl noko_clock::Clock for ScriptedClock {
    fn now(&self) -> noko_clock::InstantUtc {
        chrono::DateTime::UNIX_EPOCH
            + chrono::Duration::milliseconds(self.0.load(Ordering::SeqCst) as i64)
    }
    fn sleep(
        &self,
        _: Duration,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + '_>> {
        Box::pin(async {})
    }
    fn sleep_until(
        &self,
        _: noko_clock::InstantUtc,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + '_>> {
        Box::pin(async {})
    }
}
fn stats_relation(args: &Value, actual: &Value, expected: &Value) -> bool {
    if args
        .get("fuel")
        .is_some_and(|fuel| matches!(crate::canon::decode_u64(fuel), Ok(0)))
    {
        return zero_fuel_makes_no_request(expected);
    }
    ["requestAttempts", "retryAttempts", "stop", "backoffTotalMs"]
        .iter()
        .all(|key| actual.get(key) == expected.get(key))
}
// Zero fuel exists only in the model; execute always attempts at least once.
fn zero_fuel_makes_no_request(expected: &Value) -> bool {
    expected.get("requestAttempts") == Some(&json!("0"))
        && expected.get("stop") == Some(&json!("retryExhausted"))
}
fn run_loop(v: &Value) -> Result<Value, AdapterError> {
    let fuel = nat(v, "fuel")?;
    if nat(v, "attempt")? != 0 {
        return Err(AdapterError::Domain(
            "runLoop requires initial attempt".into(),
        ));
    }
    if fuel == 0 {
        return Ok(json!({"modelOnlyZeroFuel": true}));
    }
    if fuel < u64::from(policy(get(v, "p")?, None)?.attempts()) {
        return Err(AdapterError::Domain(
            "runLoop requires sufficient fuel".into(),
        ));
    }
    execute(v)
}
fn run(v: &Value) -> Result<Value, AdapterError> {
    execute(v)
}
fn execute(v: &Value) -> Result<Value, AdapterError> {
    let policy = policy(get(v, "p")?, Some(get(v, "j")?))?;
    let script = get(v, "script")?;
    let steps = get(script, "steps")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("steps".into()))?;
    let fallback = get(script, "default")?;
    let mut parsed = Vec::new();
    for step in steps.iter().chain(std::iter::once(fallback)) {
        let verdict = get(step, "verdict")?;
        parsed.push((
            bool_field(step, "succeeded")?,
            nat(step, "elapsedAfterMs")?,
            bool_field(step, "canceledBeforeSleep")?,
            Verdict {
                retryable: bool_field(verdict, "retryable")?,
                retry_after: optional(verdict, "retryAfterMs")?.map(Duration::from_millis),
            },
        ));
    }
    if !parsed
        .last()
        .is_some_and(|(success, _, _, verdict)| *success || !verdict.retryable)
    {
        return Err(AdapterError::Domain("default step must terminate".into()));
    }
    let idem = bool_field(v, "idempotent")?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let clock = ScriptedClock(AtomicU64::new(0));
    let cancel = Default::default();
    let future = noko_retry::execute(
        &clock,
        Clone::clone(&cancel),
        &policy,
        idem,
        |verdict: &Verdict| *verdict,
        |attempt| {
            let (success, elapsed, canceled, verdict) = parsed
                .get(attempt as usize)
                .unwrap_or_else(|| &parsed[parsed.len() - 1]);
            clock.0.store(*elapsed, Ordering::SeqCst);
            if *canceled {
                cancel.cancel();
            }
            std::future::ready(if *success { Ok(()) } else { Err(*verdict) })
        },
    );
    if v.get("preCanceled")
        .is_some_and(|value| value == &json!(true))
    {
        cancel.cancel();
    }
    let (_, stats) = runtime.block_on(future);
    let reason = match stats.stop_reason {
        StopReason::NotStarted => "notStarted",
        StopReason::NonRetryable => "nonRetryable",
        StopReason::RetryDisabled => "retryDisabled",
        StopReason::RetryExhausted => "retryExhausted",
        StopReason::MethodNotRetryable => "methodNotRetryable",
        StopReason::Canceled => "canceled",
        StopReason::Succeeded => "succeeded",
    };
    Ok(
        json!({"requestAttempts":stats.request_attempts.to_string(),"retryAttempts":stats.retry_attempts.to_string(),"stop":reason,"backoffTotalMs":stats.backoff_total.as_millis().to_string()}),
    )
}

#[cfg(test)]
mod tests {
    #[test]
    fn replay_foundation_retry() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../testdata/formal/Foundation.Retry.jsonl");
        crate::vectors::replay_vectors(&root).expect("Retry vectors must replay");
    }
}
