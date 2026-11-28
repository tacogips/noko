use std::{
    thread,
    time::{Duration, Instant},
};

use noko_jsengine::{BoaFilterEngine, JsError, JsFilterEngine, JsLimits};
use serde_json::{Map, json};
use tokio_util::sync::CancellationToken;

fn evaluate(
    engine: &BoaFilterEngine,
    expr: &str,
    vars: &Map<String, serde_json::Value>,
) -> Result<bool, JsError> {
    engine.eval_bool(expr, vars, CancellationToken::new())
}

#[test]
fn strict_boolean_and_binding() {
    let engine = BoaFilterEngine::default();
    let vars = json!({"count":5, "tag":"prod", "nested":{"ok":true}})
        .as_object()
        .unwrap()
        .clone();
    assert_eq!(
        evaluate(&engine, "count > 3 && tag === 'prod' && nested.ok", &vars),
        Ok(true)
    );
    assert_eq!(evaluate(&engine, "false", &vars), Ok(false));
    for expr in ["1", "'x'", "null", "undefined", "({})", "[]"] {
        assert!(
            matches!(
                evaluate(&engine, expr, &vars),
                Err(JsError::NonBoolean { .. })
            ),
            "{expr}"
        );
    }
}

#[test]
fn syntax_exceptions_and_isolation() {
    let engine = BoaFilterEngine::default();
    let vars = Map::new();
    for expr in ["while(true){}", "1 +"] {
        assert!(matches!(
            evaluate(&engine, expr, &vars),
            Err(JsError::Syntax(_))
        ));
    }
    assert!(matches!(
        evaluate(&engine, "(() => { throw new Error('boom'); })()", &vars),
        Err(JsError::Exception(_))
    ));
    assert_eq!(
        evaluate(
            &engine,
            "(() => { globalThis.leaked = 42; return true; })()",
            &vars
        ),
        Ok(true)
    );
    assert_eq!(
        evaluate(&engine, "typeof globalThis.leaked === 'undefined'", &vars),
        Ok(true)
    );
}

#[test]
fn budget_and_caps() {
    let limits = JsLimits {
        max_instructions: 10_000,
        ..JsLimits::default()
    };
    let engine = BoaFilterEngine::new(limits);
    let vars = Map::new();
    for expr in [
        "(() => { while (true) {} })()",
        "(() => { function f(){ return f(); } return f(); })()",
    ] {
        assert_eq!(evaluate(&engine, expr, &vars), Err(JsError::Interrupted));
    }
    let engine = BoaFilterEngine::new(JsLimits {
        max_expression_bytes: 3,
        ..limits
    });
    assert_eq!(
        evaluate(&engine, "true", &vars),
        Err(JsError::ExpressionTooLarge)
    );
    let engine = BoaFilterEngine::new(JsLimits {
        max_variable_bytes: 1,
        ..limits
    });
    assert_eq!(
        evaluate(&engine, "true", &vars),
        Err(JsError::VariablesTooLarge)
    );
    let token = CancellationToken::new();
    token.cancel();
    assert_eq!(
        engine.eval_bool("true", &vars, token),
        Err(JsError::Interrupted)
    );
}

#[test]
fn live_cancellation_and_duration_interrupt() {
    let engine = BoaFilterEngine::new(JsLimits {
        max_duration: Duration::from_secs(2),
        max_instructions: u64::MAX,
        ..JsLimits::default()
    });
    let token = CancellationToken::new();
    let thread_token = token.clone();
    let worker = thread::spawn(move || {
        thread::sleep(Duration::from_millis(20));
        thread_token.cancel();
    });
    let start = Instant::now();
    assert_eq!(
        engine.eval_bool("(() => { while (true) {} })()", &Map::new(), token),
        Err(JsError::Interrupted)
    );
    assert!(start.elapsed() < Duration::from_secs(1));
    worker.join().unwrap();
    let engine = BoaFilterEngine::new(JsLimits {
        max_duration: Duration::from_millis(20),
        max_instructions: u64::MAX,
        ..JsLimits::default()
    });
    let start = Instant::now();
    assert_eq!(
        evaluate(&engine, "(() => { while (true) {} })()", &Map::new()),
        Err(JsError::Interrupted)
    );
    assert!(start.elapsed() < Duration::from_secs(1));
}
