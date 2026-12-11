#![cfg(unix)]

use noko_clock::FakeClock;
use noko_httpx::{ClientOptions, HttpxClient};
use noko_pkg::{
    archive::{ArchiveMethod, pack_package_archive},
    github::GitEnvironment,
    index::{
        IndexChecksum, IndexError, IndexKind, IndexMode, PublicationRecord, generate_index,
        package_filesystem_key, read_archive_entries, read_subset, release_archive_url,
        update_index,
    },
    integrity::inspect_package,
    manifest::INTEGRITY_FORMAT,
    publish::{
        PublishError, PublishMode, PublishRequest, PullRequestRequest, PullRequestTransport,
        publish,
    },
    registries::{
        RegistryError, RegistryRootContent, RegistryRootSource, RegistrySelection, candidate_roots,
        managed_cache_root, read_registry_config, registry_index_url, select_registries,
    },
    search::{
        DiscoveryCommand, DiscoveryOutput, RegistryDiscovery, SearchFilter, find_archive,
        render_packages,
    },
};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use serde_json::{Value, json};
use std::{
    fs,
    future::Future,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    pin::Pin,
};
use tokio_util::sync::CancellationToken;
use url::Url;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path},
};

const REGISTRY_URL: &str = "https://github.com/example/publications";
const WORKFLOW: &[u8] = br#"{"id":"entry","nodes":[]}"#;
const ACTION: &[u8] = b"#!/bin/sh\nexit 0\n";

struct Workspace {
    _temporary: tempfile::TempDir,
    cwd: PathBuf,
    home: PathBuf,
    sibling: PathBuf,
}

impl Workspace {
    fn new() -> Self {
        let temporary = tempfile::tempdir().unwrap();
        let base = temporary.path().canonicalize().unwrap();
        let cwd = base.join("work");
        let home = base.join("home");
        fs::create_dir(&cwd).unwrap();
        fs::create_dir(&home).unwrap();
        Self {
            _temporary: temporary,
            cwd,
            home,
            sibling: base.join("work-packages"),
        }
    }

    fn config(&self, namespace: &str, entries: Value) -> PathBuf {
        let directory = self.cwd.join(namespace).join("workflow-packages");
        fs::create_dir_all(&directory).unwrap();
        let target = directory.join("registries.json");
        write_json(&target, &json!({"registries": entries}));
        target
    }
}

fn write_json(path: &Path, value: &Value) {
    fs::write(path, serde_json::to_vec(value).unwrap()).unwrap();
}

fn write_index(root: &Path, values: Value) {
    fs::create_dir_all(root).unwrap();
    write_json(
        &root.join("registry-index.json"),
        &json!({"packages": values}),
    );
}

fn mock_index(name: &str) -> Value {
    json!({"packages": [{"name":name,"directory":format!("packages/{name}"),"version":"1.0.0"}]})
}

fn item_names(packages: &[noko_pkg::search::RegistryPackage]) -> Vec<&str> {
    packages
        .iter()
        .map(|entry| entry.package.name.as_str())
        .collect()
}

#[test]
fn registry_configuration_precedence_and_ordered_roots() {
    let world = Workspace::new();
    assert!(
        read_registry_config(&world.cwd)
            .unwrap()
            .registries
            .is_empty()
    );
    world.config(
        ".riela",
        json!([{"id":"legacy","url":"https://github.com/example/legacy"}]),
    );
    assert_eq!(
        read_registry_config(&world.cwd).unwrap().registries[0].id,
        "legacy"
    );

    let current = world.config(
        ".noko",
        json!([
            {"id":"primary","url":REGISTRY_URL, "defaultBranch":"stable/v1","localPath":"checkout"},
            {"id":"secondary","url":"https://github.com/example/secondary"}
        ]),
    );
    let config = read_registry_config(&world.cwd).unwrap();
    assert_eq!(
        config
            .registries
            .iter()
            .map(|registry| registry.id.as_str())
            .collect::<Vec<_>>(),
        ["primary", "secondary"]
    );
    fs::write(&current, b"{").unwrap();
    assert!(matches!(
        read_registry_config(&world.cwd),
        Err(RegistryError::Json(_))
    ));
    world.config(".noko", serde_json::to_value(&config.registries).unwrap());

    let only_id = select_registries(
        &config,
        &RegistrySelection {
            registry: Some("primary".into()),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(only_id, [config.registries[0].clone()]);
    assert_eq!(
        registry_index_url(&only_id[0]).unwrap().as_str(),
        "https://raw.githubusercontent.com/example/publications/stable/v1/registry-index.json"
    );
    assert!(matches!(
        select_registries(&config, &RegistrySelection { registry:Some("unknown".into()), local_path:Some("another".into()), ..Default::default() }),
        Err(RegistryError::NotFound(id)) if id == "unknown"
    ));
    let explicit = select_registries(
        &config,
        &RegistrySelection {
            registry_url: Some("https://github.com/EXAMPLE/secondary.git/".into()),
            registry: Some("primary".into()),
            branch: Some("release".into()),
            local_path: None,
        },
    )
    .unwrap();
    assert_eq!(explicit[0].id, "secondary");
    assert_eq!(explicit[0].default_branch, "release");
    let by_id = select_registries(
        &config,
        &RegistrySelection {
            registry_url: Some("https://github.com/example/new-location".into()),
            registry: Some("primary".into()),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(by_id[0].id, "primary");
    assert_eq!(by_id[0].local_path.as_deref(), Some(Path::new("checkout")));
    let ad_hoc = select_registries(
        &config,
        &RegistrySelection {
            registry_url: Some("https://github.com/owned/new.git".into()),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(ad_hoc[0].id, "github-owned-new");
    assert_eq!(ad_hoc[0].default_branch, "main");
    let local = select_registries(
        &config,
        &RegistrySelection {
            local_path: Some("override".into()),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(local[0].id, "local");
    assert!(local[0].url.is_empty());
    for url in [
        "http://github.com/a/b",
        "https://user@github.com/a/b",
        "https://github.com:443/a/b",
        "https://github.com/a/b?x",
        "https://github.com/a/b/tree/main",
        "https://github.com/a/..",
    ] {
        assert!(
            matches!(
                select_registries(
                    &config,
                    &RegistrySelection {
                        registry_url: Some(url.into()),
                        ..Default::default()
                    }
                ),
                Err(RegistryError::InvalidUrl)
            ),
            "{url}"
        );
    }

    let registry = &config.registries[0];
    let roots = candidate_roots(&world.cwd, &world.home, registry, None).unwrap();
    assert_eq!(
        roots
            .iter()
            .map(|root| (&root.path, root.source))
            .collect::<Vec<_>>(),
        [
            (&world.cwd.join("checkout"), RegistryRootSource::Configured),
            (&world.sibling, RegistryRootSource::Sibling),
            (
                &world.home.join(".noko/registries/primary"),
                RegistryRootSource::Managed
            ),
        ]
    );
    assert!(
        roots
            .iter()
            .all(|root| root.availability().unwrap().is_none())
    );
    fs::create_dir_all(roots[0].path.join("packages")).unwrap();
    assert_eq!(
        roots[0].availability().unwrap(),
        Some(RegistryRootContent::Packages)
    );
    write_index(&roots[0].path, json!([]));
    assert_eq!(
        roots[0].availability().unwrap(),
        Some(RegistryRootContent::Index)
    );
    let override_roots = candidate_roots(
        &world.cwd,
        &world.home,
        registry,
        Some(Path::new("override")),
    )
    .unwrap();
    assert_eq!(override_roots.len(), 1);
    assert_eq!(override_roots[0].path, world.cwd.join("override"));
    assert_eq!(override_roots[0].source, RegistryRootSource::Flag);
}

#[tokio::test]
async fn search_auto_refreshes_missing_roots_and_preserves_cached_bytes_on_invalid_refresh() {
    let world = Workspace::new();
    world.config(".noko", json!([{"id":"main","url":REGISTRY_URL}]));
    let server = MockServer::start().await;
    let http = HttpxClient::new(ClientOptions::default());
    let discovery = RegistryDiscovery::new(&world.cwd, &world.home, &http)
        .with_raw_origin(Url::parse(&server.uri()).unwrap())
        .unwrap();
    let cancellation = CancellationToken::new();
    let selection = RegistrySelection::default();
    let filter = SearchFilter::default();
    assert!(
        discovery
            .discover(
                DiscoveryCommand::List,
                &selection,
                &filter,
                false,
                &cancellation
            )
            .await
            .unwrap()
            .is_empty()
    );
    assert!(server.received_requests().await.unwrap().is_empty());

    let response = mock_index("from-remote");
    let expected = serde_json::to_vec(&response).unwrap();
    let guard = Mock::given(method("GET"))
        .and(path("/example/publications/main/registry-index.json"))
        .and(header("Accept", "application/json"))
        .respond_with(ResponseTemplate::new(200).set_body_bytes(expected.as_slice()))
        .expect(1)
        .mount_as_scoped(&server)
        .await;
    let records = discovery
        .discover(
            DiscoveryCommand::Search,
            &selection,
            &filter,
            false,
            &cancellation,
        )
        .await
        .unwrap();
    assert_eq!(item_names(&records), ["from-remote"]);
    assert_eq!(records[0].root.source, RegistryRootSource::Managed);
    let config = read_registry_config(&world.cwd).unwrap();
    let cache = managed_cache_root(&world.home, &config.registries[0]).unwrap();
    let file = cache.join("registry-index.json");
    assert_eq!(fs::read(&file).unwrap(), expected);
    let cached = discovery
        .discover(
            DiscoveryCommand::Search,
            &selection,
            &filter,
            false,
            &cancellation,
        )
        .await
        .unwrap();
    assert_eq!(cached, records);
    drop(guard);

    let bad = Mock::given(method("GET"))
        .and(path("/example/publications/main/registry-index.json"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(json!({"packages":[{"name":"bad","directory":"../outside"}]})),
        )
        .expect(1)
        .mount_as_scoped(&server)
        .await;
    assert!(matches!(
        discovery
            .discover(
                DiscoveryCommand::Search,
                &selection,
                &filter,
                true,
                &cancellation
            )
            .await,
        Err(RegistryError::Index(IndexError::Invalid(_)))
    ));
    assert_eq!(fs::read(&file).unwrap(), expected);
    assert_eq!(fs::read_dir(&cache).unwrap().count(), 1);
    drop(bad);

    let new = Mock::given(method("GET"))
        .and(path("/example/publications/main/registry-index.json"))
        .respond_with(ResponseTemplate::new(200).set_body_json(mock_index("replaced")))
        .expect(1)
        .mount_as_scoped(&server)
        .await;
    let refreshed = discovery
        .discover(
            DiscoveryCommand::Search,
            &selection,
            &filter,
            true,
            &cancellation,
        )
        .await
        .unwrap();
    assert_eq!(item_names(&refreshed), ["replaced"]);
    drop(new);
}

#[tokio::test]
async fn configured_and_sibling_roots_win_without_refresh_and_local_flag_replaces_them() {
    let world = Workspace::new();
    world.config(
        ".noko",
        json!([{"id":"main","url":REGISTRY_URL,"localPath":"explicit-config"}]),
    );
    let server = MockServer::start().await;
    let http = HttpxClient::new(ClientOptions::default());
    let discovery = RegistryDiscovery::new(&world.cwd, &world.home, &http)
        .with_raw_origin(Url::parse(&server.uri()).unwrap())
        .unwrap();
    let selection = RegistrySelection::default();
    let config = read_registry_config(&world.cwd).unwrap();
    let registry = &config.registries[0];
    let configured = world.cwd.join("explicit-config");
    let cache = managed_cache_root(&world.home, registry).unwrap();
    let cancellation = CancellationToken::new();

    write_index(
        &world.sibling,
        json!([
            {"name":"shared","directory":"packages/shared","title":"Sibling"},
            {"name":"sibling","directory":"packages/sibling"}
        ]),
    );
    write_index(
        &cache,
        json!([
            {"name":"shared","directory":"packages/shared","title":"Managed"},
            {"name":"managed","directory":"packages/managed"}
        ]),
    );
    fs::create_dir_all(configured.join("packages/ignored")).unwrap();
    fs::write(
        configured.join("packages/ignored/noko-package.json"),
        b"bad manifest would fail scan",
    )
    .unwrap();
    write_index(
        &configured,
        json!([{"name":"shared","directory":"packages/shared","title":"Configured"}]),
    );
    let records = discovery
        .discover(
            DiscoveryCommand::Search,
            &selection,
            &SearchFilter::default(),
            false,
            &cancellation,
        )
        .await
        .unwrap();
    assert_eq!(item_names(&records), ["managed", "shared", "sibling"]);
    assert_eq!(records[1].package.title.as_deref(), Some("Configured"));
    assert_eq!(records[1].root.source, RegistryRootSource::Configured);

    fs::remove_dir_all(&configured).unwrap();
    let sibling = discovery
        .discover(
            DiscoveryCommand::Search,
            &selection,
            &SearchFilter {
                query: Some("shared".into()),
                ..Default::default()
            },
            false,
            &cancellation,
        )
        .await
        .unwrap();
    assert_eq!(sibling[0].package.title.as_deref(), Some("Sibling"));

    let override_path = world.cwd.join("override");
    workflow_tree(&override_path.join("packages/local"), "local");
    let local = discovery
        .discover(
            DiscoveryCommand::Search,
            &RegistrySelection {
                local_path: Some("override".into()),
                ..Default::default()
            },
            &SearchFilter::default(),
            false,
            &cancellation,
        )
        .await
        .unwrap();
    assert_eq!(item_names(&local), ["local"]);
    assert_eq!(local[0].package.workflow_ids, ["entry"]);
    assert_eq!(local[0].root.source, RegistryRootSource::Flag);
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn index_two_schemas_preserve_search_fields_filters_and_archive_selection() {
    let world = Workspace::new();
    world.config(".noko", json!([{"id":"main","url":REGISTRY_URL}]));
    let archive_sha = "3".repeat(64);
    let published = json!({
        "schemaVersion":1, "irrelevant":true, "registry":{"id":"main","extra":0},
        "packages":[
            {"name":"zulu","directory":"packages/zulu","description":"needle","tags":["Garden"],"backends":["Hal"]},
            {"name":"alpha","directory":"packages/z","kind":"node-addon","title":"Needle",
             "tags":["garden"],"backends":["HAL"],"addons":[{"name":"needle-addon","execution":{"kind":"needle-executor","extra":42}}],
             "checksum":{"algorithm":"md5","value":"abc"}},
            {"name":"alpha","directory":"packages/a","title":"NeedLE","description":"contains needle",
             "tags":["Garden"],"backends":["Hal"],"workflow":{"directory":"flows/needle"},
             "plugins":[{"name":"needle-plugin","execution":{"kind":"needle-executor"}}],
             "archiveURL":"https://github.com/example/download","archiveSHA256":archive_sha},
            {"name":"beta","directory":"packages/b","title":"needle","tags":["other"],"backends":["Hal"]}
        ]
    });
    fs::create_dir_all(&world.sibling).unwrap();
    write_json(&world.sibling.join("registry-index.json"), &published);
    let index = read_subset(&serde_json::to_vec(&published).unwrap()).unwrap();
    assert_eq!(index.packages[1].kind, IndexKind::Plugin);
    assert!(
        matches!(&index.packages[1].checksum, Some(IndexChecksum::Legacy { algorithm, value }) if algorithm=="md5" && value=="abc")
    );
    let entries = read_archive_entries(&serde_json::to_vec(&published).unwrap()).unwrap();
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].archive_sha256, format!("sha256:{archive_sha}"));
    assert!(matches!(
        index.archive_entry("alpha"),
        Err(IndexError::AmbiguousArchive(_))
    ));
    let generated = json!({"packages":[{"name":"single","directory":"packages/single","workflowIds":["id"],"checksum":"abc","checksumAlgorithm":"md5"}]});
    let parsed = read_subset(&serde_json::to_vec(&generated).unwrap()).unwrap();
    assert_eq!(
        parsed.packages[0].checksum,
        Some(IndexChecksum::Text("abc".into()))
    );

    let http = HttpxClient::new(ClientOptions::default());
    let discovery = RegistryDiscovery::new(&world.cwd, &world.home, &http);
    let records = discovery
        .discover(
            DiscoveryCommand::Search,
            &RegistrySelection::default(),
            &SearchFilter {
                query: Some("NEEDLE".into()),
                tags: vec!["unknown".into(), "GARDEN".into()],
                backends: vec!["none".into(), "hal".into()],
                limit: Some(2),
            },
            false,
            &CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(item_names(&records), ["alpha", "alpha"]);
    assert_eq!(
        records
            .iter()
            .map(|entry| entry.package.directory.as_str())
            .collect::<Vec<_>>(),
        ["packages/a", "packages/z"]
    );
    assert_eq!(
        records[0].matched_fields,
        [
            "title",
            "description",
            "workflowIds",
            "plugins",
            "pluginExecution"
        ]
    );
    assert_eq!(
        records[1].matched_fields,
        ["title", "addons", "addonExecution"]
    );
    assert!(
        render_packages(&records, DiscoveryCommand::Search, DiscoveryOutput::Table)
            .starts_with("PACKAGE\tWORKFLOW\tREGISTRY\tTAGS\tSUMMARY\nalpha\tneedle\tmain")
    );
    assert!(
        render_packages(&records, DiscoveryCommand::List, DiscoveryOutput::Table)
            .contains("PACKAGE\tVERSION\tKIND\tTAGS\tSTATUS")
    );
    assert!(
        render_packages(&records, DiscoveryCommand::Search, DiscoveryOutput::Text)
            .ends_with("Next: noko workflow package")
    );

    for filter in [
        SearchFilter {
            tags: vec!["absent".into()],
            ..Default::default()
        },
        SearchFilter {
            backends: vec!["absent".into()],
            ..Default::default()
        },
    ] {
        let absent = discovery
            .discover(
                DiscoveryCommand::Search,
                &RegistrySelection::default(),
                &filter,
                false,
                &CancellationToken::new(),
            )
            .await
            .unwrap();
        assert!(absent.is_empty());
    }

    let registry = &read_registry_config(&world.cwd).unwrap().registries[0];
    assert!(matches!(
        find_archive(&world.cwd, &world.home, registry, None, "alpha"),
        Err(RegistryError::Index(IndexError::AmbiguousArchive(_)))
    ));
    let mut single = published;
    single["packages"].as_array_mut().unwrap().remove(1);
    write_json(&world.sibling.join("registry-index.json"), &single);
    assert_eq!(
        find_archive(&world.cwd, &world.home, registry, None, "alpha")
            .unwrap()
            .unwrap(),
        entries[0]
    );
    let insecure = json!({"packages":[{"name":"one","archiveURL":"https://@github.com/a","archiveSHA256":archive_sha}]});
    assert!(matches!(
        read_archive_entries(&serde_json::to_vec(&insecure).unwrap()),
        Err(IndexError::MissingArchive(_))
    ));
}

fn workflow_tree(root: &Path, name: &str) -> String {
    fs::create_dir_all(root).unwrap();
    fs::write(root.join("workflow.json"), WORKFLOW).unwrap();
    let mut manifest = json!({
        "name":name, "version":"1.0.0",
        "integrity":{"algorithm":"sha256","format":INTEGRITY_FORMAT,"digest":format!("sha256:{}", "0".repeat(64))}
    });
    let path = root.join("noko-package.json");
    write_json(&path, &manifest);
    let digest = inspect_package(root).unwrap().digest().to_owned();
    manifest["integrity"]["digest"] = json!(digest);
    write_json(&path, &manifest);
    digest
}

fn plugin_tree(root: &Path, id: &str) -> String {
    fs::create_dir_all(root.join("bin")).unwrap();
    fs::write(
        root.join("noko-plugin.toml"),
        format!(
            r#"
id = "{id}"
name = "Fixture"
version = "1.0.0"
[[actions]]
name = "run"
executable = "bin/run"
workflow_ids = ["noko/example"]
host_scopes = ["read"]
"#
        ),
    )
    .unwrap();
    let action = root.join("bin/run");
    fs::write(&action, ACTION).unwrap();
    fs::set_permissions(action, fs::Permissions::from_mode(0o755)).unwrap();
    inspect_package(root).unwrap().digest().to_owned()
}

fn release_archive(registry: &Path, source: &Path, name: &str, digest: &str) -> PathBuf {
    let directory = registry.join("releases/download/1.0.0");
    fs::create_dir_all(&directory).unwrap();
    let file = directory.join(format!("{}-1.0.0.nokopkg", package_filesystem_key(name)));
    assert_eq!(
        pack_package_archive(source, &file, ArchiveMethod::Store, Some(digest)).unwrap(),
        digest
    );
    file
}

#[test]
fn generate_index_checks_real_archive_bytes_and_single_encodes_scoped_assets() {
    let world = Workspace::new();
    let registry = world.cwd.join("checkout");
    let scoped_name = "@example/analysis";
    let package = registry
        .join("packages")
        .join(package_filesystem_key(scoped_name))
        .join("workflow");
    let digest = workflow_tree(&package, scoped_name);
    let archived = release_archive(&registry, &package, scoped_name, &digest);
    let raw_hash = ring::digest::digest(&ring::digest::SHA256, &fs::read(archived).unwrap());
    let hash = format!(
        "sha256:{}",
        raw_hash
            .as_ref()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect::<String>()
    );
    workflow_tree(&registry.join("packages/zeta"), "zeta");
    workflow_tree(&registry.join("packages/alpha"), "alpha");

    let drafted = update_index(&registry, "main", Some(REGISTRY_URL), IndexMode::DryRun).unwrap();
    assert!(!drafted.up_to_date);
    let destination = registry.join("registry-index.json");
    assert!(!destination.exists());
    let result = update_index(&registry, "main", Some(REGISTRY_URL), IndexMode::Write).unwrap();
    assert_eq!(
        result
            .index
            .packages
            .iter()
            .map(|package| package.name.as_str())
            .collect::<Vec<_>>(),
        [scoped_name, "alpha", "zeta"]
    );
    let first = &result.index.packages[0];
    assert_eq!(
        first.archive_url.as_deref(),
        Some(
            "https://github.com/example/publications/releases/download/1.0.0/%40example%2Fanalysis-1.0.0.nokopkg"
        )
    );
    assert_eq!(first.archive_sha256.as_deref(), Some(hash.as_str()));
    assert_ne!(hash, digest);
    assert_eq!(
        first.archive_url.as_deref(),
        Some(
            release_archive_url(REGISTRY_URL, scoped_name, "1.0.0")
                .unwrap()
                .as_str()
        )
    );
    assert!(result.index.packages[1].archive_sha256.is_none());
    assert_eq!(
        generate_index(&registry, "main", Some(REGISTRY_URL)).unwrap(),
        result.index
    );
    let canonical = fs::read(&destination).unwrap();
    assert!(
        update_index(&registry, "main", Some(REGISTRY_URL), IndexMode::Check)
            .unwrap()
            .up_to_date
    );
    fs::write(&destination, b"{}\n").unwrap();
    assert!(matches!(
        update_index(&registry, "main", Some(REGISTRY_URL), IndexMode::Check),
        Err(IndexError::Stale)
    ));
    assert_eq!(fs::read(&destination).unwrap(), b"{}\n");
    update_index(&registry, "main", Some(REGISTRY_URL), IndexMode::Write).unwrap();
    assert_eq!(fs::read(&destination).unwrap(), canonical);

    // A real checked archive and its SHA do not excuse a stale workflow tree.
    let definition = package.join("workflow.json");
    fs::write(
        &definition,
        br#"{"id":"entry","description":"changed","nodes":[]}"#,
    )
    .unwrap();
    for mode in [IndexMode::Write, IndexMode::Check] {
        assert!(matches!(
            update_index(&registry, "main", Some(REGISTRY_URL), mode),
            Err(IndexError::DigestMismatch(name)) if name == scoped_name
        ));
        assert_eq!(fs::read(&destination).unwrap(), canonical);
    }
    fs::write(definition, WORKFLOW).unwrap();
    assert!(
        update_index(&registry, "main", Some(REGISTRY_URL), IndexMode::Check)
            .unwrap()
            .up_to_date
    );
}

struct NoPublishTransport;

impl ProcessRunner for NoPublishTransport {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        panic!("local fixture must not invoke Git")
    }
}

impl PullRequestTransport for NoPublishTransport {
    fn create<'a>(
        &'a self,
        _: &'a PullRequestRequest,
    ) -> Pin<Box<dyn Future<Output = Result<String, PublishError>> + Send + 'a>> {
        panic!("local fixture must not create a pull request")
    }
}

#[tokio::test]
async fn generate_index_plugin_only_binds_publication_identity_and_preserves_last_index() {
    let world = Workspace::new();
    let registry = world.cwd.join("checkout");
    fs::create_dir(&registry).unwrap();
    let authored = world.cwd.join("source");
    let digest = plugin_tree(&authored, "fixture");
    let published = publish(
        &PublishRequest {
            source: authored,
            working_directory: world.cwd.clone(),
            registry_root: registry.clone(),
            registry_id: "main".into(),
            registry_url: Some(REGISTRY_URL.into()),
            dry_run: false,
            yes: true,
            force: false,
            mode: PublishMode::Direct,
            branch: "main".into(),
            trusted_digest: Some(digest.clone()),
            source_revision: None,
        },
        &FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap()),
        &NoPublishTransport,
        &GitEnvironment::default(),
        &NoPublishTransport,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    let source = registry.join("packages/fixture/workflow");
    let archive = release_archive(&registry, &source, "fixture", &digest);
    let archive_bytes = fs::read(&archive).unwrap();
    let outer_sha = format!(
        "sha256:{}",
        ring::digest::digest(&ring::digest::SHA256, &archive_bytes)
            .as_ref()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect::<String>()
    );
    let record_path = registry.join("registry/fixture.json");
    let original_record = fs::read(&record_path).unwrap();
    let record: PublicationRecord = serde_json::from_slice(&original_record).unwrap();
    assert_eq!(published.publication, record);
    assert_eq!(
        record,
        PublicationRecord::new("fixture", "main", &digest).unwrap()
    );
    let indexed = update_index(&registry, "main", Some(REGISTRY_URL), IndexMode::Write).unwrap();
    let entry = &indexed.index.packages[0];
    assert_eq!(entry.kind, IndexKind::Plugin);
    assert_eq!(entry.name, "fixture");
    assert_eq!(entry.integrity.as_ref().unwrap()["digest"], digest);
    assert_eq!(entry.archive_sha256.as_deref(), Some(outer_sha.as_str()));
    assert_ne!(outer_sha, digest);
    assert!(source.join("noko-plugin.toml").is_file());
    assert!(!source.join("noko-package.json").exists());
    assert!(!source.join("riela-package.json").exists());
    let index = registry.join("registry-index.json");
    let original = fs::read(&index).unwrap();
    let assert_rejected = |digest_error| {
        for mode in [IndexMode::Write, IndexMode::Check] {
            let error = update_index(&registry, "main", Some(REGISTRY_URL), mode).unwrap_err();
            if digest_error {
                assert!(matches!(error, IndexError::DigestMismatch(name) if name == "fixture"));
            } else {
                assert!(matches!(error, IndexError::InvalidPublication(name) if name == "fixture"));
            }
            assert_eq!(fs::read(&index).unwrap(), original);
            assert_eq!(fs::read(&archive).unwrap(), archive_bytes);
        }
    };
    fs::remove_file(&record_path).unwrap();
    assert_rejected(false);
    let mut missing_checksum = serde_json::to_value(&record).unwrap();
    missing_checksum.as_object_mut().unwrap().remove("checksum");
    write_json(&record_path, &missing_checksum);
    assert_rejected(false);
    for (field, value) in [
        ("packageName", json!("wrong")),
        ("registryId", json!("other")),
        ("sourcePath", json!("packages/not-fixture")),
        ("checksum", json!("md5:not-v1")),
    ] {
        let mut changed = serde_json::to_value(&record).unwrap();
        changed[field] = value;
        write_json(&record_path, &changed);
        assert_rejected(false);
    }
    fs::write(&record_path, b"{malformed").unwrap();
    assert_rejected(false);
    fs::write(&record_path, original_record).unwrap();
    assert!(
        update_index(&registry, "main", Some(REGISTRY_URL), IndexMode::Check)
            .unwrap()
            .up_to_date
    );
    fs::write(source.join("bin/run"), b"#!/bin/sh\nexit 1\n").unwrap();
    assert_rejected(true);
    assert_eq!(
        serde_json::from_slice::<PublicationRecord>(&fs::read(record_path).unwrap()).unwrap(),
        record
    );
    fs::write(source.join("bin/run"), ACTION).unwrap();
    assert!(
        update_index(&registry, "main", Some(REGISTRY_URL), IndexMode::Check)
            .unwrap()
            .up_to_date
    );
}

#[tokio::test]
async fn plugin_catalog_stalled_body_obeys_cancellation() {
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let catalog = noko_pkg::plugin_catalog::PluginCatalog::new(&format!(
        "http://{}/",
        listener.local_addr().unwrap()
    ))
    .unwrap();
    let token = CancellationToken::new();
    let cancel = token.clone();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut buf = [0; 1024];
        assert!(socket.read(&mut buf).await.unwrap() > 0);
        socket
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n")
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        cancel.cancel();
        tokio::time::sleep(Duration::from_secs(3)).await;
    });
    let error = tokio::time::timeout(Duration::from_secs(2), catalog.index(&token))
        .await
        .expect("body read hung")
        .unwrap_err();
    assert!(error.contains("cancel"), "{error}");
    server.abort();
}

#[tokio::test]
async fn plugin_catalog_stalled_body_obeys_timeout() {
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let catalog = noko_pkg::plugin_catalog::PluginCatalog::new(&format!(
        "http://{}/",
        listener.local_addr().unwrap()
    ))
    .unwrap();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut buf = [0; 1024];
        assert!(socket.read(&mut buf).await.unwrap() > 0);
        socket
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n")
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_secs(40)).await;
    });
    let error = tokio::time::timeout(
        Duration::from_secs(35),
        catalog.index(&CancellationToken::new()),
    )
    .await
    .expect("body read hung")
    .unwrap_err();
    assert!(error.contains("timed out"), "{error}");
    server.abort();
}
