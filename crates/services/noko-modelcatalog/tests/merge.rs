use noko_modelcatalog::{ExecutionBackend, ModelCatalog, ModelEntry, ModelSource, merge_models};
use std::collections::{BTreeMap, BTreeSet};

fn model(id: &str, label: &str) -> ModelEntry {
    ModelEntry {
        id: id.into(),
        label: label.into(),
        backend: ExecutionBackend::Codex,
        reasoning_efforts: vec![],
        options: BTreeMap::new(),
        sources: BTreeSet::new(),
    }
}

#[test]
fn merge_order_and_reported_wins() {
    let mut reported = model("m", "reported");
    reported.options.insert("color".into(), "blue".into());
    let mut custom = model("m", "custom");
    custom.options.insert("color".into(), "red".into());
    let merged = merge_models(
        vec![model("m", "default")],
        vec![model("m", "manifest")],
        vec![reported],
        vec![custom],
    );
    assert_eq!(merged.len(), 1);
    assert_eq!(merged[0].label, "reported");
    assert_eq!(
        merged[0].options.get("color").map(String::as_str),
        Some("blue")
    );
    assert_eq!(
        merged[0].sources,
        BTreeSet::from([
            ModelSource::Default,
            ModelSource::Manifest,
            ModelSource::Reported,
            ModelSource::Custom
        ])
    );
}

#[test]
fn merge_is_deterministic_under_permutation() {
    let mut entries = vec![model("z", "Z"), model("a", "first"), model("a", "second")];
    let mut anthropic = model("b", "Anthropic");
    anthropic.backend = ExecutionBackend::Anthropic;
    anthropic.reasoning_efforts = vec!["high".into()];
    let mut openai = model("a", "OpenAI");
    openai.backend = ExecutionBackend::OpenAi;
    openai.reasoning_efforts = vec!["high".into()];
    entries.extend([anthropic, openai]);
    let merged = merge_models(entries.clone(), vec![], vec![], vec![]);
    entries.reverse();
    assert_eq!(merged, merge_models(entries, vec![], vec![], vec![]));
    assert_eq!(
        merged
            .iter()
            .map(|m| (m.backend.id(), m.id.as_str()))
            .collect::<Vec<_>>(),
        vec![
            ("anthropic", "b"),
            ("codex", "a"),
            ("codex", "z"),
            ("openai", "a")
        ]
    );
    assert!(merged[0].reasoning_efforts.is_empty());
    assert_eq!(merged[3].reasoning_efforts, vec!["high"]);
    for backend in ExecutionBackend::ALL {
        let mut entry = model("reasoning", "reasoning");
        entry.backend = backend;
        entry.reasoning_efforts = vec!["high".into()];
        let result = merge_models(vec![entry], vec![], vec![], vec![]);
        let expected = if matches!(
            backend,
            ExecutionBackend::Codex | ExecutionBackend::OpenAi | ExecutionBackend::Antigravity
        ) {
            vec!["high"]
        } else {
            vec![]
        };
        assert_eq!(result[0].reasoning_efforts, expected, "{backend:?}");
    }
}

#[test]
fn model_unknown_diagnostic() {
    let catalog = ModelCatalog { models: vec![] };
    let error = catalog
        .resolve(ExecutionBackend::Codex, "missing")
        .unwrap_err();
    assert!(error.to_string().contains("model_unknown"));
}

#[test]
fn antigravity_manifest_keeps_reasoning_models_through_merge() {
    let merged = merge_models(vec![], noko_modelcatalog::manifest_models(), vec![], vec![]);
    let antigravity: Vec<_> = merged
        .iter()
        .filter(|model| model.backend == ExecutionBackend::Antigravity)
        .collect();
    assert_eq!(
        antigravity
            .iter()
            .map(|model| model.id.as_str())
            .collect::<Vec<_>>(),
        [
            "antigravity",
            "claude-opus-5-5",
            "claude-sonnet-5-5",
            "gemini-3.8-flash",
            "gemini-4-argon",
            "gemini-4-carbon",
            "gemini-4-hydrogen",
            "gemini-4-neon",
        ]
    );
    for model in antigravity {
        let expected: &[&str] = if model.id == "antigravity" {
            &[]
        } else {
            &["low", "medium", "high", "xhigh"]
        };
        assert_eq!(model.reasoning_efforts, expected, "{}", model.id);
    }
}

#[test]
fn antigravity_provider_runs_agy() {
    assert!(noko_modelcatalog::builtin_providers().contains(&(
        ExecutionBackend::Antigravity,
        noko_modelcatalog::ProviderKind::CliAgent {
            binary: "agy".into()
        }
    )));
}
