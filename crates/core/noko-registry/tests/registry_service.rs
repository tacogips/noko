#![cfg(unix)]

use noko_registry::{
    catalog::{Catalog, CatalogError, ResolveError, WorkflowQuery, WorkflowScope},
    mutable::{MutableError, MutableRegistry},
    service::RegistryService,
};
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::{Arc, Barrier},
};

struct Fixture {
    _temp: tempfile::TempDir,
    registry: PathBuf,
    home: PathBuf,
    temporary: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let registry = base.join("temporary-workflows");
        fs::create_dir(base.join("project")).unwrap();
        let state = registry.join(".registry-state");
        fs::create_dir_all(state.join("locks")).unwrap();
        fs::create_dir_all(state.join("transactions")).unwrap();
        fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
        fs::set_permissions(
            state.join("transactions"),
            fs::Permissions::from_mode(0o700),
        )
        .unwrap();
        fs::create_dir(registry.join("sample")).unwrap();
        fs::write(registry.join("sample/workflow.json"), ORIGINAL).unwrap();
        let home = base.join("home");
        fs::create_dir(&home).unwrap();
        Self {
            _temp: temp,
            registry,
            home,
            temporary: base,
        }
    }
    fn store(&self) -> MutableRegistry {
        MutableRegistry::with_history_home(
            self.registry.clone(),
            self.temporary.clone(),
            self.home.clone(),
        )
    }
    fn service(&self) -> RegistryService {
        RegistryService::new(self.store())
    }
    fn configured_service(&self) -> RegistryService {
        RegistryService::with_catalog(
            self.store(),
            Catalog::new(
                self.temporary.join("project"),
                self.temporary.clone(),
                self.store(),
            ),
        )
    }
    fn candidate(&self, name: &str, definition: &[u8]) -> PathBuf {
        let directory = self.temporary.join(name);
        fs::create_dir(&directory).unwrap();
        fs::write(directory.join("workflow.json"), definition).unwrap();
        directory
    }
    fn revision(&self) -> String {
        self.store()
            .open("sample", &|_| true)
            .unwrap()
            .definition_revision
    }
}

const ORIGINAL: &[u8] = br#"{"id":"sample","nodes":[{"id":"run","kind":"agent"}]}"#;
const UPDATED: &[u8] = br#"{"id":"sample","nodes":[{"id":"next","kind":"agent"}]}"#;
const OTHER: &[u8] = br#"{"id":"sample","nodes":[{"id":"other","kind":"agent"}]}"#;

fn files(path: &Path) -> Vec<(PathBuf, Vec<u8>)> {
    fn visit(base: &Path, path: &Path, result: &mut Vec<(PathBuf, Vec<u8>)>) {
        if !path.exists() {
            return;
        }
        let mut entries: Vec<_> = fs::read_dir(path)
            .unwrap()
            .map(|e| e.unwrap().path())
            .collect();
        entries.sort();
        for entry in entries {
            if entry.is_dir() {
                visit(base, &entry, result);
            } else {
                result.push((
                    entry.strip_prefix(base).unwrap().to_owned(),
                    fs::read(&entry).unwrap(),
                ));
            }
        }
    }
    let mut result = Vec::new();
    visit(path, path, &mut result);
    result
}

#[test]
fn registry_service_update_and_stale_preserve_definition_and_history() {
    let f = Fixture::new();
    let old = f.revision();
    let new = f
        .service()
        .update_definition("sample", &old, UPDATED, &|_| true)
        .unwrap();
    assert_ne!(new, old);
    assert_eq!(f.revision(), new);
    assert_eq!(
        fs::read(f.registry.join("sample/workflow.json")).unwrap(),
        UPDATED
    );
    let before = files(&f.home);
    assert!(!before.is_empty(), "successful edit must record history");
    assert!(matches!(
        f.service()
            .update_definition("sample", &old, OTHER, &|_| true),
        Err(MutableError::RegistryConflict)
    ));
    assert_eq!(
        fs::read(f.registry.join("sample/workflow.json")).unwrap(),
        UPDATED
    );
    assert_eq!(files(&f.home), before);
}

#[test]
fn registry_service_concurrent_compare_and_swap_has_one_winner() {
    let f = Fixture::new();
    let revision = f.revision();
    let service = Arc::new(f.service());
    let barrier = Arc::new(Barrier::new(3));
    let mut threads = Vec::new();
    for replacement in [UPDATED, OTHER] {
        let service = Arc::clone(&service);
        let barrier = Arc::clone(&barrier);
        let revision = revision.clone();
        threads.push(std::thread::spawn(move || {
            barrier.wait();
            service.update_definition("sample", &revision, replacement, &|_| true)
        }));
    }
    barrier.wait();
    let outcomes: Vec<_> = threads
        .into_iter()
        .map(|thread| thread.join().unwrap())
        .collect();
    assert_eq!(outcomes.iter().filter(|result| result.is_ok()).count(), 1);
    assert_eq!(
        outcomes
            .iter()
            .filter(|result| matches!(
                result,
                Err(MutableError::RegistryConflict | MutableError::WouldBlock)
            ))
            .count(),
        1
    );
    if outcomes
        .iter()
        .any(|result| matches!(result, Err(MutableError::WouldBlock)))
    {
        assert!(matches!(
            service.update_definition("sample", &revision, OTHER, &|_| true),
            Err(MutableError::RegistryConflict)
        ));
    }
    let current = fs::read(f.registry.join("sample/workflow.json")).unwrap();
    assert!(current == UPDATED || current == OTHER);
}

#[test]
fn registry_service_editor_copy_on_write_and_redaction() {
    let f = Fixture::new();
    let bundle = f.registry.join("sample");
    fs::write(bundle.join("workflow.json"), br#"{"id":"sample","nodeRegistry":[{"id":"first","kind":"task","nodeFile":"node.json"},{"id":"second","kind":"task","nodeFile":"node.json"}]}"#).unwrap();
    let node = br#"{"nodeType":"agent","promptTemplateFile":"prompt.txt"}"#;
    let prompt = b"credential secret-value here";
    fs::write(bundle.join("node.json"), node).unwrap();
    fs::write(bundle.join("prompt.txt"), prompt).unwrap();
    let old = f.revision();
    let service = f.service();
    let mut redactor = noko_redact::Redactor::new();
    redactor.register_secret("secret-value");
    let settings = service
        .editor_node_settings("sample", "first", &old, &redactor, &|_| true)
        .unwrap();
    assert_eq!(settings.prompt, None);
    assert!(settings.prompt_hidden);
    let new = service
        .update_editor_node_settings(
            "sample",
            "first",
            &old,
            &settings.asset_revision,
            Some("new prompt"),
            None,
            &|_| true,
        )
        .unwrap();
    assert_ne!(new, old);
    assert_eq!(fs::read(bundle.join("node.json")).unwrap(), node);
    assert_eq!(fs::read(bundle.join("prompt.txt")).unwrap(), prompt);
    let workflow: serde_json::Value =
        serde_json::from_slice(&fs::read(bundle.join("workflow.json")).unwrap()).unwrap();
    let first = workflow["nodeRegistry"][0]["nodeFile"].as_str().unwrap();
    assert!(first.starts_with("editor-node-") && first.ends_with(".json"));
    assert_eq!(workflow["nodeRegistry"][1]["nodeFile"], "node.json");
    let copied: serde_json::Value =
        serde_json::from_slice(&fs::read(bundle.join(first)).unwrap()).unwrap();
    assert_eq!(copied["promptTemplate"], "new prompt");
    assert!(copied.get("promptTemplateFile").is_none());
}

fn directory_query() -> WorkflowQuery {
    WorkflowQuery {
        scope: WorkflowScope::Auto,
        name: "sample".into(),
        origin_id: None,
        include_deactivated: false,
    }
}

fn raw_revision(bytes: &[u8]) -> String {
    ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

#[test]
fn guarded_directory_update_publishes_adjacent_inputs_and_returns_the_raw_revision() {
    let f = Fixture::new();
    let adjacent = f.registry.join("adjacent");
    fs::create_dir(&adjacent).unwrap();
    let adjacent_definition =
        br#"{"id":"adjacent","nodeRegistry":[{"id":"base","nodeFile":"node.json"}]}"#;
    fs::write(adjacent.join("workflow.json"), adjacent_definition).unwrap();
    fs::write(adjacent.join("node.json"), br#"{"nodeType":"agent"}"#).unwrap();
    let live = f.registry.join("sample");
    fs::write(live.join("before.txt"), b"old asset").unwrap();
    let authored = br#"{
  "id": "sample",
  "nodeRegistry": [{"id":"local","nodeRef":{"workflowId":"adjacent","nodeId":"base"}}],
  "description": "Replacement and its reviewed results"
}
"#;
    let source = f.candidate("replacement", authored);
    fs::write(source.join("EXPECTED_RESULTS.md"), b"provided asset").unwrap();

    let service = f.configured_service();
    let query = directory_query();
    let selected = service.resolve(&query).unwrap();
    let old = f.revision();
    let result = service.update(&query, &old, &source, &|_| true).unwrap();
    assert_eq!(result.workflow_id.as_str(), "sample");
    assert_eq!(result.origin_id, selected.candidate.origin_id);
    assert_eq!(result.definition_revision, raw_revision(authored));
    assert_eq!(f.revision(), result.definition_revision);
    let json = serde_json::to_value(&result).unwrap();
    assert_eq!(json["workflow_id"], "sample");
    assert_eq!(json["origin_id"], result.origin_id);
    assert!(json.get("definition_revision").is_none());
    assert!(json.get("definitionRevision").is_none());
    assert_eq!(service.fetch(&query).unwrap().1, authored);
    assert_eq!(
        fs::read(live.join("EXPECTED_RESULTS.md")).unwrap(),
        b"provided asset"
    );
    assert!(!live.join("before.txt").exists());
    assert_eq!(
        fs::read(adjacent.join("workflow.json")).unwrap(),
        adjacent_definition
    );
    assert_eq!(fs::read(source.join("workflow.json")).unwrap(), authored);

    let snapshots = f.home.join(".noko/workflow-history/sample/snapshots");
    let mut snapshot_names: Vec<_> = fs::read_dir(snapshots)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .collect();
    snapshot_names.sort();
    assert_eq!(snapshot_names.len(), 2);
    assert!(snapshot_names[0].starts_with("registry-after-"));
    assert!(snapshot_names[1].starts_with("registry-before-"));

    let history_before = files(&f.home);
    let contents_before = files(&live);
    let stale = f.candidate("stale", OTHER);
    assert!(matches!(
        service.update(&query, &old, &stale, &|_| true),
        Err(CatalogError::Mutable(MutableError::RegistryConflict))
    ));
    assert_eq!(files(&f.home), history_before);
    assert_eq!(files(&live), contents_before);
}

#[test]
fn guarded_directory_update_rejects_an_immutable_winning_shadow_and_bad_origin() {
    let f = Fixture::new();
    let service = f.configured_service();
    let mutable_origin = service
        .resolve(&directory_query())
        .unwrap()
        .candidate
        .origin_id;
    let shadow = f.temporary.join("project/.noko/workflows/sample");
    fs::create_dir_all(&shadow).unwrap();
    fs::write(shadow.join("workflow.json"), ORIGINAL).unwrap();
    let source = f.candidate("replacement", UPDATED);
    let old = f.revision();
    let mut query = directory_query();
    let immutable_origin = service.resolve(&query).unwrap().candidate.origin_id;

    assert!(matches!(
        service.update(&query, &old, &source, &|_| true),
        Err(CatalogError::InvalidSource)
    ));
    query.origin_id = Some(immutable_origin);
    assert!(matches!(
        service.update(&query, &old, &source, &|_| true),
        Err(CatalogError::InvalidSource)
    ));
    query.scope = WorkflowScope::User;
    assert!(matches!(
        service.update(&query, &old, &source, &|_| true),
        Err(CatalogError::Resolve(ResolveError::InvalidOrigin))
    ));
    assert_eq!(f.revision(), old);
    assert!(files(&f.home).is_empty());
    assert_eq!(fs::read(shadow.join("workflow.json")).unwrap(), ORIGINAL);

    query.scope = WorkflowScope::Auto;
    query.origin_id = Some(mutable_origin.clone());
    let result = service.update(&query, &old, &source, &|_| true).unwrap();
    assert_eq!(result.origin_id, mutable_origin);
    assert_eq!(service.fetch(&query).unwrap().1, UPDATED);
    assert_eq!(fs::read(shadow.join("workflow.json")).unwrap(), ORIGINAL);
}

#[test]
fn guarded_directory_update_bounds_the_current_and_replacement_raw_definitions() {
    const LIMIT: usize = 512 * 1024;
    let f = Fixture::new();
    let service = f.configured_service();
    let query = directory_query();
    let old = f.revision();
    let mut large = UPDATED.to_vec();
    large.resize(LIMIT + 1, b' ');
    let oversized = f.candidate("oversized", &large);
    assert!(matches!(
        service.update(&query, &old, &oversized, &|_| true),
        Err(CatalogError::Mutable(MutableError::Filesystem(
            noko_fsafe::FsafeError::TooLarge
        )))
    ));
    assert!(files(&f.home).is_empty());
    assert_eq!(f.revision(), old);

    let boundary = f.candidate("boundary", &large[..LIMIT]);
    let result = service.update(&query, &old, &boundary, &|_| true).unwrap();
    assert_eq!(result.definition_revision, raw_revision(&large[..LIMIT]));

    f.store().replace("sample", &oversized, &|_| true).unwrap();
    let oversized_revision = f.revision();
    assert_eq!(oversized_revision, raw_revision(&large));
    let hist_before = files(&f.home);
    assert!(matches!(
        service.update(&query, &oversized_revision, &boundary, &|_| true),
        Err(CatalogError::Mutable(MutableError::Filesystem(
            noko_fsafe::FsafeError::TooLarge
        )))
    ));
    assert_eq!(f.revision(), oversized_revision);
    assert_eq!(files(&f.home), hist_before);
}

#[test]
fn guarded_directory_update_concurrent_requests_have_one_winner() {
    let f = Fixture::new();
    let revision = f.revision();
    let service = Arc::new(f.configured_service());
    let barrier = Arc::new(Barrier::new(3));
    let candidates = [
        f.candidate("first-candidate", UPDATED),
        f.candidate("second-candidate", OTHER),
    ];
    let threads = candidates.clone().map(|source| {
        let revision = revision.clone();
        let service = Arc::clone(&service);
        let barrier = Arc::clone(&barrier);
        std::thread::spawn(move || {
            barrier.wait();
            service.update(&directory_query(), &revision, &source, &|_| true)
        })
    });
    barrier.wait();
    let outcomes = threads.map(|thread| thread.join().unwrap());
    assert_eq!(outcomes.iter().filter(|result| result.is_ok()).count(), 1);
    assert_eq!(
        outcomes
            .iter()
            .filter(|result| matches!(
                result,
                Err(CatalogError::Mutable(
                    MutableError::RegistryConflict | MutableError::WouldBlock
                ))
            ))
            .count(),
        1
    );
    let persisted = service.fetch(&directory_query()).unwrap().1;
    assert!(
        persisted == UPDATED || persisted == OTHER,
        "one complete candidate must win"
    );
    let winner = outcomes
        .iter()
        .find_map(|result| result.as_ref().ok())
        .unwrap();
    assert_eq!(winner.definition_revision, raw_revision(&persisted));
    let history = files(&f.home);
    assert!(matches!(
        service.update(&directory_query(), &revision, &candidates[0], &|_| true),
        Err(CatalogError::Mutable(MutableError::RegistryConflict))
    ));
    assert_eq!(service.fetch(&directory_query()).unwrap().1, persisted);
    assert_eq!(files(&f.home), history);
}

#[test]
fn guarded_directory_update_rechecks_live_revision_before_history_or_publication() {
    let f = Fixture::new();
    let adjacent = f.registry.join("adjacent");
    fs::create_dir(&adjacent).unwrap();
    fs::write(
        adjacent.join("workflow.json"),
        br#"{"id":"adjacent","nodeRegistry":[{"id":"base","nodeFile":"node.json"}]}"#,
    )
    .unwrap();
    fs::write(adjacent.join("node.json"), br#"{"nodeType":"agent"}"#).unwrap();
    let source = f.candidate(
        "replacement",
        br#"{"id":"sample","nodeRegistry":[{"id":"local","nodeRef":{"workflowId":"adjacent","nodeId":"base"}}]}"#,
    );
    let revision = f.revision();
    let live = f.registry.join("sample/workflow.json");
    let changed = std::cell::Cell::new(false);
    let result = f
        .configured_service()
        .update(&directory_query(), &revision, &source, &|id| {
            if id == "adjacent" && !changed.replace(true) {
                fs::write(&live, OTHER).unwrap();
            }
            true
        });
    assert!(changed.get());
    assert!(matches!(
        result,
        Err(CatalogError::Mutable(MutableError::RegistryConflict))
    ));
    assert_eq!(fs::read(live).unwrap(), OTHER);
    assert!(files(&f.home).is_empty());
    for state in ["staging", "transactions"] {
        assert_eq!(
            fs::read_dir(f.registry.join(".registry-state").join(state))
                .unwrap()
                .count(),
            0,
        );
    }
}
