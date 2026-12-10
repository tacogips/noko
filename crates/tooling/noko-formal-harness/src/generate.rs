//! Reproducible corpus generation from examples, boundaries, and seeded strategies.
use crate::{
    canon::canonical_json,
    manifest::{Sidecar, sha256},
    pool::OraclePool,
    protocol::{OracleReply, OracleRequest},
    vectors::Vector,
};
use proptest::{
    strategy::{Strategy, ValueTree},
    test_runner::{Config, RngAlgorithm, TestRng, TestRunner},
};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::Path,
    process::Command,
    time::Duration,
};

/// Generate vectors for selected registry modules.
pub fn generate(root: &Path, oracle: &Path, modules: &[String], all: bool) -> Result<(), String> {
    let entries = crate::adapters::entries();
    let known: BTreeSet<_> = entries.iter().map(|e| e.module).collect();
    for module in modules {
        if !known.contains(module.as_str()) {
            return Err(format!("unknown module {module}"));
        }
    }
    let output = Command::new(oracle)
        .env_clear()
        .arg("--examples-jsonl")
        .output()
        .map_err(|e| e.to_string())?;
    if !output.status.success() {
        return Err(format!(
            "examples command failed: {}",
            String::from_utf8_lossy(&output.stderr)
        ));
    }
    let examples = output
        .stdout
        .split(|b| *b == b'\n')
        .filter(|line| !line.is_empty())
        .map(serde_json::from_slice::<Value>)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| e.to_string())?;
    let pool = OraclePool::new(oracle.to_path_buf(), vec![], 1, Duration::from_secs(30))
        .map_err(|e| e.to_string())?;
    for module in known
        .into_iter()
        .filter(|m| all || modules.iter().any(|s| s == m))
    {
        let runnable: Vec<_> = entries
            .iter()
            .filter(|e| e.module == module && e.kind.call().is_some())
            .collect();
        if runnable.is_empty() {
            eprintln!("no runnable entries for {module}; no vectors generated");
            continue;
        }
        let mut vectors = Vec::new();
        let mut seeds = BTreeMap::new();
        let mut counts = BTreeMap::new();
        for entry in runnable {
            let seed_hash = ring::digest::digest(
                &ring::digest::SHA256,
                format!("noko-formal-v1/{module}/{}", entry.function).as_bytes(),
            );
            let seed = &seed_hash.as_ref()[..16];
            let seed_hex: String = seed.iter().map(|b| format!("{b:02x}")).collect();
            seeds.insert(entry.function.to_owned(), seed_hex.clone());
            let mut args = Vec::new();
            let mut seen = BTreeSet::new();
            let mut add = |value: Value, provenance: String| {
                if seen.insert(canonical_json(&value)) {
                    args.push((value, provenance));
                }
            };
            // Lean examples may include inputs outside the adapter's explicitly
            // declared finite domain. Keep the corpus within that domain so an
            // exhaustive replay neither omits valid cases nor includes unsupported ones.
            let domain = crate::r#gen::exhaustive_domain(module, entry.function)
                .map(|values| values.iter().map(canonical_json).collect::<BTreeSet<_>>());
            for example in examples
                .iter()
                .filter(|v| v["module"] == module && v["fn"] == entry.function)
            {
                if example_in_adapter_domain(module, entry.function, &example["args"])
                    && domain
                        .as_ref()
                        .is_none_or(|values| values.contains(&canonical_json(&example["args"])))
                {
                    add(example["args"].clone(), "example".into());
                }
            }
            for boundary in crate::r#gen::boundaries(module, entry.function) {
                add(boundary, "boundary".into());
            }
            let target =
                crate::r#gen::exhaustive_domain_size(module, entry.function).unwrap_or(200);
            if args.len() < target {
                let strategy = crate::r#gen::strategy(module, entry.function)
                    .ok_or_else(|| format!("missing strategy for {module}/{}", entry.function))?;
                let mut bytes = [0; 32];
                bytes[..16].copy_from_slice(seed);
                let mut runner = TestRunner::new_with_rng(
                    Config {
                        failure_persistence: None,
                        ..Config::default()
                    },
                    TestRng::from_seed(RngAlgorithm::ChaCha, &bytes),
                );
                for n in 0..100_000 {
                    if args.len() >= target {
                        break;
                    }
                    let value = strategy
                        .new_tree(&mut runner)
                        .map_err(|e| e.to_string())?
                        .current();
                    if seen.insert(canonical_json(&value)) {
                        args.push((value, format!("seed:{seed_hex}#{n}")));
                    }
                }
            }
            if args.len() < target {
                return Err(format!(
                    "insufficient distinct inputs for {module}/{}",
                    entry.function
                ));
            }
            counts.insert(entry.function.to_owned(), args.len());
            for (id, (args, provenance)) in args.into_iter().enumerate() {
                let request = OracleRequest {
                    id: id as u64,
                    module: module.to_owned(),
                    function: entry.function.to_owned(),
                    args,
                };
                let expected = match pool.request(&request).map_err(|e| e.to_string())? {
                    OracleReply::Ok { result, .. } => result,
                    OracleReply::Err { error, .. } => {
                        serde_json::json!({"ok": false, "error": error})
                    }
                };
                vectors.push(Vector {
                    request,
                    expected,
                    provenance,
                });
            }
        }
        vectors.sort_by(|a, b| {
            (&a.request.function, a.request.id).cmp(&(&b.request.function, b.request.id))
        });
        let mut data = String::new();
        for vector in vectors {
            data.push_str(&canonical_json(
                &serde_json::to_value(vector).map_err(|e| e.to_string())?,
            ));
            data.push('\n');
        }
        let dir = root.join("testdata/formal");
        fs::write(dir.join(format!("{module}.jsonl")), &data).map_err(|e| e.to_string())?;
        let inputs = crate::manifest::module_inputs(root, module)?;
        let sidecar = Sidecar {
            module: module.into(),
            seeds,
            counts,
            vectors_sha256: sha256(data.as_bytes()),
            inputs,
        };
        let mut json = serde_json::to_string_pretty(&sidecar).map_err(|e| e.to_string())?;
        json.push('\n');
        fs::write(dir.join(format!("{module}.manifest.json")), json).map_err(|e| e.to_string())?;
    }
    Ok(())
}

// Some Lean examples describe states the real adapter explicitly cannot construct.
// This applies only to imported examples, never to arbitrary adapter failures.
fn example_in_adapter_domain(module: &str, function: &str, args: &Value) -> bool {
    match (module, function) {
        ("Protocol.AcpStateMachine", "dequeueAtIdle") => {
            !(args.pointer("/s/phase/kind").and_then(Value::as_str) == Some("idle")
                && args
                    .pointer("/s/heldPrompts")
                    .and_then(Value::as_array)
                    .is_some_and(|held| !held.is_empty()))
        }
        ("Protocol.GatewayKitGqlBudget", "checkDocumentBudget") => !args
            .pointer("/doc/astInputValues")
            .and_then(Value::as_array)
            .is_some_and(|values| !values.is_empty()),
        _ => true,
    }
}

#[cfg(test)]
mod example_domain_tests {
    use super::example_in_adapter_domain;
    use serde_json::json;

    #[test]
    fn excludes_only_declared_nonconstructible_lean_examples() {
        let idle_held = json!({"s":{"phase":{"kind":"idle"},"heldPrompts":[["k", "1"]]}});
        let idle_empty = json!({"s":{"phase":{"kind":"idle"},"heldPrompts":[]}});
        let running_held = json!({"s":{"phase":{"kind":"running"},"heldPrompts":[["k", "1"]]}});
        assert!(!example_in_adapter_domain(
            "Protocol.AcpStateMachine",
            "dequeueAtIdle",
            &idle_held
        ));
        assert!(example_in_adapter_domain(
            "Protocol.AcpStateMachine",
            "dequeueAtIdle",
            &idle_empty
        ));
        assert!(example_in_adapter_domain(
            "Protocol.AcpStateMachine",
            "dequeueAtIdle",
            &running_held
        ));
        assert!(example_in_adapter_domain(
            "Protocol.AcpStateMachine",
            "submitPrompt",
            &idle_held
        ));
        let ast = json!({"doc":{"astInputValues":[{"kind":"scalar","fields":{}}]}});
        let empty = json!({"doc":{"astInputValues":[]}});
        assert!(!example_in_adapter_domain(
            "Protocol.GatewayKitGqlBudget",
            "checkDocumentBudget",
            &ast
        ));
        assert!(example_in_adapter_domain(
            "Protocol.GatewayKitGqlBudget",
            "checkDocumentBudget",
            &empty
        ));
        assert!(example_in_adapter_domain(
            "Protocol.GatewayKitGqlBudget",
            "validateMutation",
            &ast
        ));
    }
}
