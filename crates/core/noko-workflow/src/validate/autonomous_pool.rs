use super::{ValidationIssue, issue};
use crate::model::{AutonomousPoolConfig, AutonomousTaskConfig};
use serde_json::{Map, Value};

pub(super) fn validate_raw(value: &Value, issues: &mut Vec<ValidationIssue>) {
    if let Some(pool) = value.pointer("/defaults/autonomousPool") {
        if pool
            .as_object()
            .is_some_and(|fields| fields.values().any(Value::is_null))
        {
            issues.push(issue(
                "/defaults/autonomousPool",
                "type",
                "explicit null is not supported",
            ));
        }
        if pool
            .get("reviewGate")
            .and_then(Value::as_object)
            .is_some_and(|fields| fields.values().any(Value::is_null))
        {
            issues.push(issue(
                "/defaults/autonomousPool/reviewGate",
                "type",
                "explicit null is not supported",
            ));
        }
        match serde_json::from_value::<AutonomousPoolConfig>(pool.clone()) {
            Ok(pool) => {
                if let Err(e) = pool.validate_non_host() {
                    issues.push(issue("/defaults/autonomousPool", "invalidField", e));
                }
            }
            Err(e) => issues.push(issue(
                "/defaults/autonomousPool",
                "invalidField",
                &e.to_string(),
            )),
        }
    }
    let mut check = |item: &Value, path: String| {
        let Some(object) = item.as_object() else {
            return;
        };
        if ["conflictZones", "maxAttempts", "maxMergeFailures"]
            .iter()
            .any(|key| object.get(*key).is_some_and(Value::is_null))
        {
            issues.push(issue(&path, "type", "explicit null is not supported"));
        }
        let fields: Map<String, Value> = ["conflictZones", "maxAttempts", "maxMergeFailures"]
            .iter()
            .filter_map(|key| {
                object
                    .get(*key)
                    .map(|value| ((*key).to_owned(), value.clone()))
            })
            .collect();
        match serde_json::from_value::<AutonomousTaskConfig>(Value::Object(fields)) {
            Ok(task) => {
                if let Err(e) = task.validate() {
                    issues.push(issue(&path, "invalidField", e));
                }
            }
            Err(e) => issues.push(issue(&path, "invalidField", &e.to_string())),
        }
    };
    if let Some(defaults) = value.get("defaults") {
        check(defaults, "/defaults".into());
    }
    for key in ["nodes", "nodeRegistry", "steps"] {
        if let Some(items) = value.get(key).and_then(Value::as_array) {
            for (i, item) in items.iter().enumerate() {
                check(item, format!("/{key}/{i}"));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;
    #[test]
    fn raw_validation_rejects_bad_fields_at_all_boundaries() {
        for input in [
            json!({"defaults":{"autonomousPool":{"retireAfterTasks":0}}}),
            json!({"defaults":{"autonomousPool":{"profile":"fast"}}}),
            json!({"defaults":{"autonomousPool":{"reviewGate":{"enabled":false}}}}),
            json!({"nodes":[{"maxAttempts":0}]}),
            json!({"steps":[{"conflictZones":[""]}]}),
        ] {
            let mut issues = vec![];
            super::validate_raw(&input, &mut issues);
            assert!(!issues.is_empty(), "{input}");
        }
    }
}

#[cfg(test)]
mod authored_tests {
    #[test]
    fn authored_task_overrides_survive_materialization() {
        let raw = br#"{"id":"demo","defaults":{"autonomousPool":{"enabled":true,"retireAfterTasks":5},"maxAttempts":4},"nodes":[{"id":"n","kind":"agent","maxAttempts":3}],"steps":[{"id":"s","nodeId":"n","maxMergeFailures":2}]}"#;
        let authored = crate::validate::validate_authored_bytes(raw).unwrap();
        assert!(
            authored
                .defaults
                .autonomous_pool
                .as_ref()
                .unwrap()
                .enabled
                .unwrap()
        );
        let definition = crate::model::WorkflowDefinition::materialize(authored).unwrap();
        let source = definition.authored();
        let resolved = crate::model::resolve_autonomous_task(
            Some(&source.defaults.autonomous_task),
            Some(&source.nodes[0].autonomous_task),
            Some(&definition.steps()[0].autonomous_task),
        );
        assert_eq!(resolved.max_attempts, Some(3));
        assert_eq!(resolved.max_merge_failures, Some(2));
    }
}
