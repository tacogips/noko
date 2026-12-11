use std::{
    future::Future,
    pin::pin,
    task::{Context as TaskContext, Poll, Waker},
    time::Instant,
};

use boa_engine::{
    Context, JsString, JsValue, Script, Source, error::EngineError, property::Attribute,
};
use serde_json::{Map, Value};
use tokio_util::sync::CancellationToken;

use crate::{JsError, JsFilterEngine, JsLimits};

/// Boa-backed filter engine. Each evaluation uses a fresh context.
#[derive(Debug, Clone, Default)]
pub struct BoaFilterEngine {
    limits: JsLimits,
}

impl BoaFilterEngine {
    #[must_use]
    pub fn new(limits: JsLimits) -> Self {
        Self { limits }
    }

    #[must_use]
    pub fn limits(&self) -> JsLimits {
        self.limits
    }
}

impl JsFilterEngine for BoaFilterEngine {
    fn eval_bool(
        &self,
        expr: &str,
        vars: &Map<String, Value>,
        cancel: CancellationToken,
    ) -> Result<bool, JsError> {
        let start = Instant::now();
        if cancel.is_cancelled() {
            return Err(JsError::Interrupted);
        }
        if expr.len() > self.limits.max_expression_bytes {
            return Err(JsError::ExpressionTooLarge);
        }
        let bytes =
            serde_json::to_vec(vars).map_err(|e| JsError::UnsupportedValue(e.to_string()))?;
        if bytes.len() > self.limits.max_variable_bytes {
            return Err(JsError::VariablesTooLarge);
        }
        if start.elapsed() >= self.limits.max_duration || self.limits.max_instructions == 0 {
            return Err(JsError::Interrupted);
        }
        let mut ctx = Context::default();
        let runtime = ctx.runtime_limits_mut();
        runtime.set_loop_iteration_limit(self.limits.max_instructions);
        runtime.set_recursion_limit(
            usize::try_from(self.limits.max_instructions.min(512)).unwrap_or(512),
        );
        let mut sorted_vars = Value::Object(vars.clone());
        sorted_vars.sort_all_objects();
        let Value::Object(sorted_vars) = sorted_vars else {
            unreachable!()
        };
        for (key, value) in &sorted_vars {
            let value = JsValue::from_json(value, &mut ctx)
                .map_err(|e| JsError::UnsupportedValue(e.to_string()))?;
            ctx.register_global_property(JsString::from(key.as_str()), value, Attribute::all())
                .map_err(|e| JsError::UnsupportedValue(e.to_string()))?;
        }
        let wrapped = format!("(function() {{ return ({expr}); }})()");
        let script = Script::parse(Source::from_bytes(&wrapped), None, &mut ctx)
            .map_err(|e| JsError::Syntax(e.to_string()))?;
        let budget = u32::try_from(self.limits.max_instructions.min(256)).unwrap_or(256);
        let mut future = pin!(script.evaluate_async_with_budget(&mut ctx, budget));
        let mut task = TaskContext::from_waker(Waker::noop());
        let mut remaining = self.limits.max_instructions;
        loop {
            if cancel.is_cancelled()
                || start.elapsed() >= self.limits.max_duration
                || remaining == 0
            {
                return Err(JsError::Interrupted);
            }
            match future.as_mut().poll(&mut task) {
                Poll::Pending => remaining = remaining.saturating_sub(u64::from(budget)),
                Poll::Ready(result) => {
                    if cancel.is_cancelled() || start.elapsed() >= self.limits.max_duration {
                        return Err(JsError::Interrupted);
                    }
                    let value = result.map_err(|e| {
                        if matches!(e.as_engine(), Some(EngineError::RuntimeLimit(_))) {
                            JsError::Interrupted
                        } else {
                            JsError::Exception(e.to_string())
                        }
                    })?;
                    return value.as_boolean().ok_or_else(|| JsError::NonBoolean {
                        got: if value.is_null() {
                            "null"
                        } else {
                            value.type_of()
                        }
                        .to_owned(),
                    });
                }
            }
        }
    }
}

#[cfg(test)]
mod canonical_tests {
    use super::*;
    #[test]
    fn object_keys_match_feature_off_order() {
        let vars: Value = serde_json::from_str(r#"{"obj":{"z":{"z":1,"a":2},"a":3}}"#).unwrap();
        let result = BoaFilterEngine::default()
            .eval_bool(
                "Object.keys(obj).join(',') === 'a,z' && Object.keys(obj.z).join(',') === 'a,z'",
                vars.as_object().unwrap(),
                CancellationToken::new(),
            )
            .unwrap();
        assert!(result);
    }
}
