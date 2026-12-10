use noko_modelcatalog::{
    ApiWire, Availability, BinaryLocator, DecisionEngine, EnvVarName, ExecutionBackend,
    FileProviderRegistry, ModelEntry, ModelSource, PassiveProbe, ProviderId, ProviderInstance,
    ProviderKind, ProviderReport, builtin_providers,
};
use noko_procrun::SystemProcessRunner;
use std::{
    collections::{BTreeMap, BTreeSet},
    path::PathBuf,
    sync::Arc,
    time::Duration,
};

fn instance(id: &str, driver: ExecutionBackend, kind: ProviderKind) -> ProviderInstance {
    ProviderInstance {
        label: None,
        id: ProviderId::parse(id).unwrap(),
        driver,
        kind,
        env: vec![],
        custom_models: vec![],
    }
}
fn cli() -> ProviderInstance {
    instance(
        "test-cli",
        ExecutionBackend::Codex,
        ProviderKind::CliAgent {
            binary: "synthetic".into(),
        },
    )
}
struct Locator(Option<PathBuf>);
impl BinaryLocator for Locator {
    fn locate(&self, _: &str) -> Option<PathBuf> {
        self.0.clone()
    }
}
fn probe(path: Option<PathBuf>) -> PassiveProbe {
    PassiveProbe::new(Arc::new(Locator(path)), Arc::new(SystemProcessRunner))
}

#[test]
fn save_remove_roundtrip_0600() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let registry = FileProviderRegistry::open(dir.path()).unwrap();
    let provider = cli();
    registry.save(provider.clone()).unwrap();
    assert_eq!(registry.get(&provider.id).unwrap(), Some(provider.clone()));
    assert_eq!(registry.list().unwrap(), vec![provider.clone()]);
    assert_eq!(
        std::fs::metadata(dir.path().join("providers.json"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
    registry.remove(&provider.id).unwrap();
    assert!(registry.list().unwrap().is_empty());
}

#[test]
fn driver_change_deletes_stale_report() {
    let dir = tempfile::tempdir().unwrap();
    let registry = FileProviderRegistry::open(dir.path()).unwrap();
    let mut provider = cli();
    registry.save(provider.clone()).unwrap();
    registry
        .record_report(ProviderReport {
            instance_id: provider.id.clone(),
            driver: provider.driver,
            availability: Availability::Available,
            version: Some("1".into()),
            reported_models: vec![
                ModelEntry {
                    id: "wrong-backend".into(),
                    label: "wrong".into(),
                    backend: ExecutionBackend::OpenAi,
                    reasoning_efforts: vec![],
                    options: BTreeMap::new(),
                    sources: BTreeSet::from([ModelSource::Reported]),
                },
                ModelEntry {
                    id: "valid-report".into(),
                    label: "valid".into(),
                    backend: ExecutionBackend::Codex,
                    reasoning_efforts: vec![],
                    options: BTreeMap::new(),
                    sources: BTreeSet::new(),
                },
            ],
            checked_at: 1,
        })
        .unwrap();
    let catalog = registry.catalog().unwrap();
    assert!(
        catalog
            .resolve(ExecutionBackend::OpenAi, "wrong-backend")
            .is_err()
    );
    assert!(
        catalog
            .resolve(ExecutionBackend::Codex, "valid-report")
            .is_ok()
    );
    provider.driver = ExecutionBackend::ClaudeCode;
    registry.save(provider).unwrap();
    assert!(registry.reports().unwrap().is_empty());
}

#[tokio::test]
async fn probe_never_reads_secret_value() {
    let provider = instance(
        "test-api",
        ExecutionBackend::OpenAi,
        ProviderKind::ApiKey {
            base_url: "https://example.invalid".into(),
            api_key_env: EnvVarName::parse("SYNTHETIC_KEY").unwrap(),
            wire: ApiWire::OpenAiChat,
        },
    );
    let env = BTreeMap::from([("SYNTHETIC_KEY".into(), "synthetic-secret-value".into())]);
    let report = probe(None).availability(&provider, &env).await;
    assert_eq!(report.availability, Availability::Available);
    assert!(
        !serde_json::to_string(&report)
            .unwrap()
            .contains("synthetic-secret-value")
    );
    let (_, kind) = builtin_providers()
        .into_iter()
        .find(|(backend, _)| *backend == ExecutionBackend::TypeSafe)
        .unwrap();
    let typesafe = instance("test-typesafe", ExecutionBackend::TypeSafe, kind);
    assert_eq!(
        probe(None)
            .availability(&typesafe, &BTreeMap::new())
            .await
            .availability,
        Availability::MissingCredential
    );
    let env = BTreeMap::from([("TYPESAFE_API_KEY".into(), "synthetic-secret-value".into())]);
    let report = probe(None).availability(&typesafe, &env).await;
    assert_eq!(report.availability, Availability::Available);
    assert!(
        !serde_json::to_string(&report)
            .unwrap()
            .contains("synthetic-secret-value")
    );
}

#[tokio::test]
async fn probe_missing_binary() {
    let report = probe(None).availability(&cli(), &BTreeMap::new()).await;
    assert_eq!(report.availability, Availability::MissingBinary);
}

#[tokio::test]
async fn probe_version_timeout_is_error() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("synthetic");
    std::fs::write(&path, "#!/bin/sh\nsleep 2\n").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    let report = probe(Some(path))
        .with_timeout(Duration::from_millis(50))
        .availability(&cli(), &BTreeMap::new())
        .await;
    assert_eq!(
        report.availability,
        Availability::Error("version command timed out".into())
    );
}

#[test]
fn typesafe_listed_as_decision_engine() {
    assert!(builtin_providers().iter().any(|(backend, kind)| *backend == ExecutionBackend::TypeSafe && matches!(kind, ProviderKind::DecisionEngine { engine: DecisionEngine::TypeSafe, question_kinds, api_key_env } if question_kinds.contains(&"Noul".to_string()) && question_kinds.contains(&"Score".to_string()) && api_key_env.as_str() == "TYPESAFE_API_KEY")));
}

#[test]
fn empty_catalog_shapes() {
    let dir = tempfile::tempdir().unwrap();
    let registry = FileProviderRegistry::open(dir.path()).unwrap();
    assert!(registry.list().unwrap().is_empty());
    assert!(registry.reports().unwrap().is_empty());
    assert!(!registry.catalog().unwrap().models.is_empty());
}
