use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_server::serving_admission::{ControllerError, ServingController};
use serde_json::{Value, json};

const fn hook(item: &'static str, why: &'static str) -> AdapterKind {
    AdapterKind::Exempt(Exemption::NeedsHook {
        crate_name: "noko-server",
        item,
        why,
    })
}
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Services.ServingAdmission",
        function: "publish",
        kind: AdapterKind::Relational {
            call: publish,
            relation: projection,
            why: "Replay the counter on a fresh controller and compare the current generation projection; publish discards any unreachable prior lease or generation.",
        },
    },
    AdapterEntry {
        module: "Services.ServingAdmission",
        function: "stop",
        kind: AdapterKind::Relational {
            call: stop,
            relation: projection,
            why: "Replay the counter on a fresh controller and compare the current generation projection; stop discards any unreachable prior lease or generation.",
        },
    },
    AdapterEntry {
        module: "Services.ServingAdmission",
        function: "close",
        kind: hook(
            "noko_server::serving_admission::ServingController::control",
            "noko_server::serving_admission::ServingController::control: Close changes a mutex-held lease using Instant::now and a clamped deadline; a model-controlled transition requires separating the clock and runtime state.",
        ),
    },
    AdapterEntry {
        module: "Services.ServingAdmission",
        function: "confirm",
        kind: hook(
            "noko_server::serving_admission::ServingController::control",
            "noko_server::serving_admission::ServingController::control: Confirm expires and checks a mutex-held lease using Instant::now; a model-controlled transition requires separating the clock and runtime state.",
        ),
    },
    AdapterEntry {
        module: "Services.ServingAdmission",
        function: "shutdownDelayMs",
        kind: AdapterKind::Direct {
            call: shutdown_delay,
        },
    },
];
fn shutdown_delay(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["cooperativeElapsed", "abortJoinElapsed"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let cooperative = crate::canon::decode_u64(&args["cooperativeElapsed"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let abort = crate::canon::decode_u64(&args["abortJoinElapsed"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let first = noko_server::formal_hooks::shutdown_grace().as_millis() as u64;
    let second = noko_server::formal_hooks::abort_join_grace().as_millis() as u64;
    Ok(json!(
        (cooperative.min(first) + abort.min(second)).to_string()
    ))
}
fn number(v: &Value) -> Result<u64, AdapterError> {
    v.as_str()
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| AdapterError::Decode("next".into()))
}
fn replay(args: &Value, publish: bool) -> Result<Value, AdapterError> {
    let next = number(&args["controller"]["next"])?;
    if next > 32 {
        return Err(AdapterError::Domain(
            "replay limited to 32 generations".into(),
        ));
    }
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    runtime.block_on(async {
        let controller = ServingController::default();
        for _ in 0..next {
            controller
                .reload(|_, _| async { Ok::<(), ControllerError>(()) })
                .await
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
        }
        if args["controller"]["current"].is_null() {
            controller.stop().await;
        }
        if publish {
            controller
                .reload(|_, _| async { Ok::<(), ControllerError>(()) })
                .await
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
        } else {
            controller.stop().await;
        }
        let observed = controller.observe().map(|o| o.generation.0);
        let current = controller.current().map(|g| g.0);
        Ok(json!({"observed":observed, "current":current, "next":next + u64::from(publish)}))
    })
}
fn publish(args: &Value) -> Result<Value, AdapterError> {
    replay(args, true)
}
fn stop(args: &Value) -> Result<Value, AdapterError> {
    replay(args, false)
}
fn projection(_: &Value, rust: &Value, oracle: &Value) -> bool {
    let expected = oracle["current"]["id"]
        .as_str()
        .and_then(|s| s.parse::<u64>().ok());
    rust["current"].as_u64() == expected
        && rust["observed"].as_u64() == expected
        && oracle["next"].as_str().and_then(|s| s.parse::<u64>().ok()) == rust["next"].as_u64()
}
