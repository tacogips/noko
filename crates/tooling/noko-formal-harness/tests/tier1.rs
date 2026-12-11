#[allow(dead_code)]
mod common;
#[test]
fn replay_available_vectors() {
    let dir = common::workspace().join("testdata/formal");
    let filter = std::env::var("NOKO_FORMAL_MODULES").ok().map(|value| {
        value
            .split(',')
            .map(str::trim)
            .filter(|module| !module.is_empty())
            .map(str::to_owned)
            .collect::<std::collections::BTreeSet<_>>()
    });
    let entries = noko_formal_harness::adapters::entries();
    let modules: std::collections::BTreeSet<_> = entries
        .iter()
        .filter(|entry| entry.kind.call().is_some())
        .map(|entry| entry.module)
        .filter(|module| filter.as_ref().is_none_or(|set| set.contains(*module)))
        .collect();
    let mut failures = Vec::new();
    if let Some(filter) = &filter {
        if filter.is_empty() {
            failures.push("NOKO_FORMAL_MODULES contains no module names".to_owned());
        }
        for module in filter {
            let module_entries: Vec<_> = entries
                .iter()
                .filter(|entry| entry.module == module)
                .collect();
            let all_exempt = !module_entries.is_empty()
                && module_entries.iter().all(|entry| {
                    matches!(
                        entry.kind,
                        noko_formal_harness::adapter::AdapterKind::Exempt(_)
                    )
                });
            if !modules.contains(module.as_str()) && !all_exempt {
                failures.push(format!(
                    "unknown or non-runnable module in NOKO_FORMAL_MODULES: {module}"
                ));
            }
        }
    }
    for module in modules {
        let path = dir.join(format!("{module}.jsonl"));
        if let Err(error) = noko_formal_harness::vectors::replay_vectors(&path) {
            failures.push(format!("{module}: {error}"));
        }
    }
    assert!(
        failures.is_empty(),
        "replay failures:\n{}",
        failures.join("\n")
    );
}

#[test]
fn replay_rejects_invalid_vectors() {
    let source = std::fs::read_to_string(
        common::workspace().join("testdata/formal/Common.GoogleTokenSource.jsonl"),
    )
    .unwrap();
    let vectors: Vec<serde_json::Value> = source
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("Common.GoogleTokenSource.jsonl");
    let check = |items: &[serde_json::Value], expected: &str| {
        let text = items
            .iter()
            .map(|item| serde_json::to_string(item).unwrap())
            .collect::<Vec<_>>()
            .join("\n");
        std::fs::write(&path, text).unwrap();
        let error = noko_formal_harness::vectors::replay_vectors(&path).unwrap_err();
        assert!(
            error.contains(expected),
            "expected {expected:?}, got {error:?}"
        );
    };

    check(&vectors[..1], "vectors do not equal the declared domain");
    let mut swapped = vectors.clone();
    swapped.swap(0, 1);
    check(&swapped, "out of order");
    let mut duplicate = vectors.clone();
    duplicate[1]["request"]["args"] = duplicate[0]["request"]["args"].clone();
    duplicate[1]["expected"] = duplicate[0]["expected"].clone();
    check(&duplicate, "duplicate args");
    let mut provenance = vectors.clone();
    provenance[0]["provenance"] = "seed:bad#1".into();
    check(&provenance, "invalid provenance");
    let mut mismatch = vectors;
    mismatch[0]["expected"] = serde_json::Value::Null;
    check(&mismatch, "mismatch");
}
