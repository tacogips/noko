#![cfg(unix)]

use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

use chrono::{DateTime, Utc};
use noko_plugin::{
    catalog::{
        BUILTIN_WORKFLOW_IDS, OfficialBinding, official_binding, retained_external_descriptors,
    },
    lifecycle::{PluginAdmission, PluginLifecycle},
    manifest::{MANIFEST_FILE, ManifestError, Platform, PluginId, PluginManifest, SandboxMode},
    registry::PluginStore,
    resolution::{PluginResolutionError, PluginResolver, ResolvedAction, ResolvedWorkflowAction},
};
use semver::Version;

// Expected identifiers from the Phase 6 catalog contract.
const EXPECTED_BUILTINS: [&str; 68] = [
    "noko/private-workflow",
    "noko/workflow-create-register-run",
    "noko/chat-reply-worker",
    "noko/improve-workflow-context",
    "noko/improve-workflow-apply",
    "noko/handover-request",
    "noko/chat-persona-router",
    "noko/chat-persona-memory-read",
    "noko/chat-persona-memory-write",
    "noko/memory-save",
    "noko/memory-load",
    "noko/memory-update",
    "noko/memory-search",
    "noko/gemini-sdk-worker",
    "noko/codex-sdk-worker",
    "noko/claude-sdk-worker",
    "noko/cursor-sdk-worker",
    "noko/typesafe-decision",
    "noko/time-signal",
    "noko/utterance-match",
    "noko/home-assistant-read",
    "noko/home-assistant-write",
    "noko/audio-segments",
    "noko/video-frames",
    "noko/speech-to-text",
    "noko/text-to-speech",
    "noko/json-route",
    "noko/page-state",
    "noko/collection-checkpoint",
    "noko/snapshot-store",
    "noko/write-intent-store",
    "noko/snapshot-scan",
    "noko/array-select",
    "noko/progress-tracker",
    "noko/command-result",
    "noko/durable-queue",
    "noko/snapshot-rotate",
    "noko/cache-exchange",
    "noko/record-manifest",
    "noko/public-web",
    "noko/public-discovery",
    "noko/web-collect",
    "noko/json-transform",
    "noko/json-compose",
    "noko/array-batch",
    "noko/array-gather",
    "noko/kv-set",
    "noko/kv-get",
    "noko/kiro-sdk-worker",
    "noko/kv-delete",
    "noko/kv-list",
    "noko/cache-configure",
    "noko/cache-put",
    "noko/cache-get",
    "noko/cache-delete",
    "noko/cache-prune",
    "noko/cache-protect",
    "noko/cache-reconcile",
    "noko/cache-maintain",
    "noko/git-commit",
    "noko/git-push",
    "noko/git-publish-branch",
    "noko/routine-create",
    "noko/routine-complete",
    "noko/routine-get",
    "noko/routine-list",
    "noko/routine-update-status",
    "noko/routine-delete",
];

const EXPECTED_RETAINED: [&str; 27] = [
    "noko/gmail-read",
    "noko/gmail-draft",
    "noko/gmail-send",
    "noko/gmail-collect",
    "noko/gmail-digest",
    "noko/x-read",
    "noko/x-collect",
    "noko/x-digest",
    "noko/youtube-read",
    "noko/youtube-collect",
    "noko/wrike-read",
    "noko/wrike-write",
    "noko/wrike-admin",
    "noko/google-service-read",
    "noko/google-service-write",
    "noko/google-analytics-read",
    "noko/google-analytics-write",
    "noko/google-analytics-admin",
    "noko/google-docs-read",
    "noko/google-docs-write",
    "noko/google-sheet-read",
    "noko/google-sheet-write",
    "noko/google-drive-read",
    "noko/google-drive-write",
    "noko/notion-read",
    "noko/notion-write",
    "noko/file-markdown-convert",
];

// Removed input spellings, each beside the canonical action it used to select.
const RETIRED_ALIASES: [(&str, &str); 37] = [
    ("gmail-gateway-read", "noko/gmail-read"),
    ("gmail-gateway-reader", "noko/gmail-read"),
    ("gmail-gateway-draft", "noko/gmail-draft"),
    ("gmail-gateway-sender", "noko/gmail-send"),
    ("mail-gateway", "noko/gmail-read"),
    ("mail-gateway-read", "noko/gmail-read"),
    ("x-gateway-read", "noko/x-read"),
    ("x-gateway-reader", "noko/x-read"),
    ("x-gateway-write", "noko/x-write"),
    ("youtube-gateway-read", "noko/youtube-read"),
    ("wrike-gateway-read", "noko/wrike-read"),
    ("wrike-gateway-write", "noko/wrike-write"),
    ("wrike-gateway-admin", "noko/wrike-admin"),
    (
        "google-analytics-gateway-read",
        "noko/google-analytics-read",
    ),
    (
        "google-analytics-gateway-write",
        "noko/google-analytics-write",
    ),
    (
        "google-analytics-gateway-admin",
        "noko/google-analytics-admin",
    ),
    ("google-service-gateway-read", "noko/google-service-read"),
    ("google-service-gateway-write", "noko/google-service-write"),
    ("google-docs-gateway-read", "noko/google-docs-read"),
    ("google-docs-gateway-write", "noko/google-docs-write"),
    ("google-sheet-gateway-read", "noko/google-sheet-read"),
    ("google-sheet-gateway-write", "noko/google-sheet-write"),
    ("google-drive-gateway-read", "noko/google-drive-read"),
    ("google-drive-gateway-write", "noko/google-drive-write"),
    ("notion-gateway-read", "noko/notion-read"),
    ("notion-gateway-write", "noko/notion-write"),
    ("instagram-gateway-read", "noko/instagram-read"),
    ("instagram-gateway-write", "noko/instagram-write"),
    ("resend-gateway-read", "noko/resend-read"),
    ("resend-gateway-write", "noko/resend-write"),
    ("thread-gateway-read", "noko/thread-read"),
    ("thread-gateway-write", "noko/thread-write"),
    ("tiktok-business-gateway-read", "noko/tiktok-business-read"),
    (
        "tiktok-business-gateway-write",
        "noko/tiktok-business-write",
    ),
    ("meta-marketing-gateway-read", "noko/meta-marketing-read"),
    ("meta-marketing-gateway-write", "noko/meta-marketing-write"),
    (
        "meta-marketing-gateway-delete",
        "noko/meta-marketing-delete",
    ),
];

macro_rules! manifests {
    ($($name:literal),+ $(,)?) => {
        &[$(include_str!(concat!("../../../plugins/", $name, "/noko-plugin.toml"))),+]
    };
}

const SHIPPED: &[&str] = manifests!(
    "anydoc",
    "gmail",
    "google-analytics",
    "google-calendar",
    "google-document-ocr",
    "google-documents",
    "google-marketing",
    "google-service",
    "instagram",
    "meta-marketing",
    "notion",
    "resend",
    "s3",
    "thread",
    "tiktok-business",
    "web",
    "webhooky",
    "wrike",
    "x",
    "youtube",
);

fn now() -> DateTime<Utc> {
    "2025-01-02T03:04:05Z".parse().unwrap()
}

fn id(name: &str) -> PluginId {
    PluginId::parse(name).unwrap()
}

fn write_executable(path: &Path) {
    fs::write(path, b"unexecuted test bytes").unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
}

struct Fixture {
    _temp: tempfile::TempDir,
    base: PathBuf,
    approved: PathBuf,
    user: PluginStore,
    project: PluginStore,
    admission: PluginAdmission,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let approved = base.join("approved");
        fs::create_dir(&approved).unwrap();
        let admission = PluginAdmission::new(
            Platform::LinuxX64,
            Version::parse("1.0.0").unwrap(),
            Some(&approved),
        )
        .unwrap();
        let user = PluginStore::create(&base.join("user")).unwrap();
        let project = PluginStore::create(&base.join("project")).unwrap();
        Self {
            _temp: temp,
            base,
            approved,
            user,
            project,
            admission,
        }
    }

    fn link(&self, store: &PluginStore, name: &str, manifest: &str) -> PathBuf {
        let source = self.base.join(name);
        fs::create_dir(&source).unwrap();
        fs::write(source.join(MANIFEST_FILE), manifest).unwrap();
        let typed = PluginManifest::parse(manifest).unwrap();
        for executable in typed
            .actions()
            .iter()
            .map(|hook| &hook.executable)
            .chain(typed.commands().iter().map(|hook| &hook.executable))
            .chain(typed.events().iter().map(|hook| &hook.executable))
            .chain(typed.startup().iter().map(|hook| &hook.executable))
        {
            let path = if let Some(name) = executable.shipped_binary_name() {
                self.approved.join(name)
            } else {
                source.join(executable.as_path())
            };
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            if !path.exists() {
                write_executable(&path);
            }
        }
        PluginLifecycle::new(store, &self.admission)
            .link(&source, now())
            .unwrap();
        source
    }

    fn stores(&self) -> [&PluginStore; 2] {
        [&self.user, &self.project]
    }

    fn disable(&self, store: &PluginStore, name: &str) {
        PluginLifecycle::new(store, &self.admission)
            .disable(&id(name), now())
            .unwrap();
    }
}

fn manifest(name: &str, workflow: &str) -> String {
    format!(
        "id = '{name}'\nname = 'Fictional fixture'\nversion = '1.0.0'\n\
         [[actions]]\nname = 'read'\nexecutable = 'bin/inspect'\n\
         workflow_ids = ['noko/{workflow}']\n\
         args = ['fixed']\nhost_scopes = ['kv:read']\nsandbox = 'bubblewrap'\ntimeout_seconds = 11\n"
    )
}

/// Register canonical actions synthesized from the fixed inventory, so that the
/// assertions do not depend on any shipped manifest.
fn link_official(fixture: &Fixture, bindings: impl IntoIterator<Item = OfficialBinding>) {
    let mut packages: BTreeMap<&str, BTreeMap<&str, OfficialBinding>> = BTreeMap::new();
    for binding in bindings {
        packages
            .entry(binding.plugin_id)
            .or_default()
            .insert(binding.action, binding);
    }
    for (package, actions) in packages {
        let mut source =
            format!("id = '{package}'\nname = 'Synthetic official fixture'\nversion = '1.0.0'\n");
        for binding in actions.values() {
            let scopes: Vec<_> = binding
                .declared_host_scopes
                .iter()
                .map(|scope| format!("'{scope}'"))
                .collect();
            source.push_str(&format!(
                "[[actions]]\nname = '{}'\nexecutable = '{}'\nworkflow_ids = ['{}']\nhost_scopes = [{}]\n",
                binding.action,
                binding.executable,
                binding.workflow_id,
                scopes.join(", ")
            ));
        }
        fixture.link(&fixture.user, package, &source);
    }
}

fn assert_pins(fixture: &Fixture, resolver: &PluginResolver<'_>, published: OfficialBinding) {
    let selected = resolved(resolver.resolve(published.workflow_id));
    assert_eq!(selected.workflow_id(), published.workflow_id);
    assert_eq!(selected.plugin_id().as_str(), published.plugin_id);
    assert_eq!(selected.action_name(), published.action);
    assert_eq!(
        selected.pinned_executable(),
        fixture.approved.join(published.executable)
    );
    assert_eq!(
        selected.declared_host_scopes(),
        published.declared_host_scopes
    );
}

fn resolved(result: Result<ResolvedWorkflowAction, PluginResolutionError>) -> Box<ResolvedAction> {
    match result {
        Ok(ResolvedWorkflowAction::External(action)) => action,
        Ok(ResolvedWorkflowAction::Builtin(id)) => panic!("unexpected built-in {id}"),
        Err(error) => panic!("failed to resolve external fixture: {error}"),
    }
}

#[test]
fn exact_plan_builtins_are_sorted_and_available_without_a_registry() {
    let mut expected = EXPECTED_BUILTINS;
    expected.sort_unstable();
    assert_eq!(expected, BUILTIN_WORKFLOW_IDS);
    let fixture = Fixture::new();
    let resolver = PluginResolver::new(&[], &fixture.admission);
    for expected in BUILTIN_WORKFLOW_IDS {
        assert!(
            matches!(resolver.resolve(expected), Ok(ResolvedWorkflowAction::Builtin(id)) if id == expected)
        );
        for namespace in ["riela/", "vemna/"] {
            let removed = expected.replacen("noko/", namespace, 1);
            assert!(matches!(
                resolver.resolve(&removed),
                Err(PluginResolutionError::InvalidIdentifier)
            ));
        }
    }
}

#[test]
fn official_metadata_matches_all_shipped_manifests_and_retained_actions_pin() {
    let fixture = Fixture::new();
    let stores = fixture.stores();
    let resolver = PluginResolver::new(&stores, &fixture.admission);
    let mut inventoried = BTreeSet::new();
    for source in SHIPPED {
        let manifest = PluginManifest::parse(source).unwrap();
        fixture.link(&fixture.user, manifest.id().as_str(), source);
        for action in manifest.actions() {
            for workflow in &action.workflow_ids {
                assert!(inventoried.insert(workflow.clone()));
                let official = official_binding(workflow).unwrap();
                assert_eq!(official.plugin_id, manifest.id().as_str());
                assert_eq!(official.action, action.name);
                assert_eq!(official.executable, action.executable.as_str());
                assert_eq!(official.declared_host_scopes, action.host_scopes);
            }
        }
    }
    assert_eq!(inventoried.len(), 62);
    for published in retained_external_descriptors() {
        assert_pins(&fixture, &resolver, published);
    }
}

#[test]
fn retained_descriptors_are_unique_canonical_bindings_that_pin() {
    let published: Vec<_> = retained_external_descriptors().collect();
    assert_eq!(retained_external_descriptors().len(), published.len());
    let ids: Vec<_> = published
        .iter()
        .map(|binding| binding.workflow_id)
        .collect();
    assert_eq!(ids, EXPECTED_RETAINED);
    assert_eq!(ids.iter().collect::<BTreeSet<_>>().len(), ids.len());

    let fixture = Fixture::new();
    link_official(&fixture, published.iter().copied());
    let stores = fixture.stores();
    let resolver = PluginResolver::new(&stores, &fixture.admission);
    for binding in published {
        assert_eq!(official_binding(binding.workflow_id), Some(binding));
        assert_pins(&fixture, &resolver, binding);
    }
}

#[test]
fn retired_namespaces_and_aliases_are_rejected_while_their_targets_are_registered() {
    let targets: Vec<_> = RETIRED_ALIASES
        .iter()
        .map(|(_, canonical)| official_binding(canonical).unwrap())
        .collect();
    let fixture = Fixture::new();
    link_official(&fixture, targets.iter().copied());
    let stores = fixture.stores();
    let resolver = PluginResolver::new(&stores, &fixture.admission);

    for ((alias, _), target) in RETIRED_ALIASES.into_iter().zip(targets) {
        assert_pins(&fixture, &resolver, target);
        let slug = target.workflow_id.strip_prefix("noko/").unwrap();
        for removed in [
            format!("riela/{alias}"),
            format!("vemna/{alias}"),
            format!("riela/{slug}"),
            format!("vemna/{slug}"),
            alias.to_owned(),
        ] {
            assert!(
                matches!(
                    resolver.resolve(&removed),
                    Err(PluginResolutionError::InvalidIdentifier)
                ),
                "{removed}"
            );
        }
        // The old slug is no longer translated within the canonical namespace.
        let untranslated = format!("noko/{alias}");
        assert!(
            matches!(
                resolver.resolve(&untranslated),
                Err(PluginResolutionError::NotFound)
            ),
            "{untranslated}"
        );
        assert_eq!(official_binding(&untranslated), None);
    }
}

#[test]
fn disabled_unique_and_ambiguous_bindings_do_not_depend_on_scope_order() {
    let fixture = Fixture::new();
    let user = fixture.link(
        &fixture.user,
        "from-user",
        &manifest("from-user", "example-read"),
    );
    fixture.link(
        &fixture.project,
        "from-project",
        &manifest("from-project", "example-read"),
    );
    let first = fixture.stores();
    let reversed = [&fixture.project, &fixture.user];
    for stores in [&first, &reversed] {
        let resolver = PluginResolver::new(stores, &fixture.admission);
        assert!(matches!(
            resolver.resolve("noko/example-read"),
            Err(PluginResolutionError::AmbiguousBinding)
        ));
    }
    fixture.disable(&fixture.project, "from-project");

    let resolver = PluginResolver::new(&reversed, &fixture.admission);
    let action = resolved(resolver.resolve("noko/example-read"));
    assert_eq!(action.plugin_id(), &id("from-user"));
    assert_eq!(action.workflow_id(), "noko/example-read");
    assert_eq!(action.plugin_root(), user);
    assert_eq!(action.pinned_executable(), user.join("bin/inspect"));
    assert_eq!(action.fixed_args(), ["fixed"]);
    assert_eq!(action.declared_host_scopes(), ["kv:read"]);
    assert_eq!(action.sandbox_mode(), SandboxMode::Bubblewrap);
    assert_eq!(action.timeout_seconds(), Some(11));
    action.require_current().unwrap();

    let binary = user.join("bin/inspect");
    fs::rename(&binary, user.join("bin/previous")).unwrap();
    write_executable(&binary);
    assert_eq!(
        action.require_current(),
        Err(PluginResolutionError::RegistrationUnavailable)
    );
    fs::remove_file(binary).unwrap();
    assert!(matches!(
        resolver.resolve("noko/example-read"),
        Err(PluginResolutionError::RegistrationUnavailable)
    ));
    fixture.disable(&fixture.user, "from-user");
    assert!(matches!(
        resolver.resolve("noko/example-read"),
        Err(PluginResolutionError::Disabled)
    ));
    assert!(matches!(
        resolver.resolve("noko/unknown-fixture"),
        Err(PluginResolutionError::NotFound)
    ));
}

#[test]
fn gates_reject_excluded_and_malformed_inputs_before_opening_registrations() {
    let fixture = Fixture::new();
    let stores = fixture.stores();
    let resolver = PluginResolver::new(&stores, &fixture.admission);
    let broken = fixture.user.path().join("registry.json");
    fs::write(&broken, b"broken registry fixture").unwrap();
    fs::set_permissions(&broken, fs::Permissions::from_mode(0o600)).unwrap();

    // All standalone Apple descriptors in the upstream workflow catalog.
    let apple = [
        "apple-notes-list",
        "apple-mail-list",
        "apple-mail-message",
        "apple-note-get",
        "apple-note-create",
        "apple-note-update-body",
        "apple-note-delete",
        "apple-note-move",
        "apple-notifications-list",
        "apple-notification-post",
        "apple-notifications-dismiss",
        "calendar-list",
        "event-search",
        "event-get",
        "event-create",
        "event-update",
        "event-delete",
        "event-alarms-set",
        "apple-clock-alarms-list",
        "apple-clock-alarm-create",
        "apple-clock-alarm-toggle",
        "apple-clock-alarm-update",
        "apple-clock-alarm-delete",
        "apple-reminder-lists",
        "apple-reminders-list",
        "apple-reminder-get",
        "apple-reminder-list-create",
        "apple-reminder-create",
        "apple-reminder-update",
        "apple-reminder-delete",
        "apple-reminder-complete",
        "apple-reminder-alarms-set",
        "apple-gateway-graphql",
        "apple-gateway-schema",
        "apple-gateway-permissions-status",
        "apple-gateway-permissions-request",
        "apple-gateway-config-validate",
        "apple-gateway-file-download",
        "apple-gateway-cache-prune",
    ];
    for slug in apple {
        assert!(matches!(
            resolver.resolve(&format!("noko/{slug}")),
            Err(PluginResolutionError::ExcludedIdentifier)
        ));
        for namespace in ["riela", "vemna"] {
            assert!(matches!(
                resolver.resolve(&format!("{namespace}/{slug}")),
                Err(PluginResolutionError::InvalidIdentifier)
            ));
        }
    }

    for input in [
        "kaiba/note-create",
        "kaiba/unlisted",
        "noko/apple-gateway-graphql",
        "noko/calendar-list",
        "noko/event-create",
        "noko/apple",
    ] {
        let Err(error) = resolver.resolve(input) else {
            panic!("excluded fixture admitted")
        };
        assert_eq!(error, PluginResolutionError::ExcludedIdentifier);
        assert!(!error.to_string().contains(input));
    }
    for input in [
        "noko/",
        "noko/-flag",
        "noko/one/two",
        "other/valid",
        "noko/Invalid",
        "noko/foo\n",
        "riela/event-alarms-set",
        "riela/calendar-write",
        "vemna/event-create",
        "vemna/apple-note-get",
        "riela/apple",
        "riela/web-collect",
        "vemna/web-collect",
        "riela/unlisted",
        "mail-gateway",
        "mail-gateway-read",
    ] {
        assert!(matches!(
            resolver.resolve(input),
            Err(PluginResolutionError::InvalidIdentifier)
        ));
    }
    assert!(matches!(
        resolver.resolve("noko/web-collect"),
        Ok(ResolvedWorkflowAction::Builtin("noko/web-collect"))
    ));
    assert!(matches!(
        resolver.resolve("noko/unlisted"),
        Err(PluginResolutionError::RegistryUnavailable)
    ));
}

#[test]
fn official_reader_cannot_bind_to_another_package_tier_or_extra_scopes() {
    let fixtures = [
        ("imposter", "noko-gmail-reader", ""),
        ("gmail", "noko-gmail-sender", ""),
        ("gmail", "noko-gmail-reader", "host_scopes = ['kv:write']\n"),
    ];
    for (package, executable, extra) in fixtures {
        let fixture = Fixture::new();
        let data = format!(
            "id = '{package}'\nname = 'Fake fixture'\nversion = '1.0.0'\n[[actions]]\nname = 'read'\nexecutable = '{executable}'\nworkflow_ids = ['noko/gmail-read']\n{extra}"
        );
        fixture.link(&fixture.user, "candidate", &data);
        let stores = fixture.stores();
        let resolver = PluginResolver::new(&stores, &fixture.admission);
        assert!(matches!(
            resolver.resolve("noko/gmail-read"),
            Err(PluginResolutionError::OfficialBindingMismatch)
        ));
    }
}

#[test]
fn explicit_web_manifest_resolution_preserves_builtin_priority_and_official_binding() {
    let fixture = Fixture::new();
    fixture.link(
        &fixture.user,
        "web",
        include_str!("../../../plugins/web/noko-plugin.toml"),
    );
    let stores = fixture.stores();
    let resolver = PluginResolver::new(&stores, &fixture.admission);
    assert!(matches!(
        resolver.resolve("noko/web-collect"),
        Ok(ResolvedWorkflowAction::Builtin("noko/web-collect"))
    ));
    let action = resolved(resolver.resolve_manifest_action("noko/web-collect"));
    assert_eq!(action.plugin_id().as_str(), "web");
    assert_eq!(action.action_name(), "collect");
    assert!(action.declared_host_scopes().is_empty());
    assert!(matches!(
        resolver.resolve_manifest_action("noko/json-route"),
        Ok(ResolvedWorkflowAction::Builtin("noko/json-route"))
    ));
}

#[test]
fn explicit_web_manifest_resolution_rejects_removed_names_impostors_and_arguments() {
    let fixture = Fixture::new();
    let resolver = PluginResolver::new(&[], &fixture.admission);
    for removed in ["riela/web-collect", "vemna/web-collect"] {
        assert!(matches!(
            resolver.resolve_manifest_action(removed),
            Err(PluginResolutionError::InvalidIdentifier)
        ));
    }

    let impostor = Fixture::new();
    impostor.link(
        &impostor.user,
        "impostor",
        "id = 'impostor'\nname = 'Impostor'\nversion = '1.0.0'\n\
         [[actions]]\nname = 'collect'\nexecutable = 'noko-web'\n\
         workflow_ids = ['noko/web-collect']\n",
    );
    let stores = impostor.stores();
    let resolver = PluginResolver::new(&stores, &impostor.admission);
    assert!(matches!(
        resolver.resolve_manifest_action("noko/web-collect"),
        Err(PluginResolutionError::OfficialBindingMismatch)
    ));
    let bad_args = Fixture::new();
    bad_args.link(
        &bad_args.user,
        "web",
        "id = 'web'\nname = 'Web'\nversion = '1.0.0'\n\
         [[actions]]\nname = 'collect'\nexecutable = 'noko-web'\n\
         workflow_ids = ['noko/web-collect']\nargs = ['--arbitrary']\n",
    );
    let stores = bad_args.stores();
    let resolver = PluginResolver::new(&stores, &bad_args.admission);
    assert!(matches!(
        resolver.resolve_manifest_action("noko/web-collect"),
        Err(PluginResolutionError::OfficialBindingMismatch)
    ));
}

#[test]
fn stale_enabled_manifest_cannot_be_silently_ignored() {
    let fixture = Fixture::new();
    let source = fixture.link(&fixture.user, "stale", &manifest("stale", "stale-read"));
    fixture.link(
        &fixture.project,
        "valid",
        &manifest("valid", "fixture-read"),
    );
    fs::write(
        source.join(MANIFEST_FILE),
        manifest("stale", "changed-read"),
    )
    .unwrap();
    let stores = fixture.stores();
    let resolver = PluginResolver::new(&stores, &fixture.admission);
    assert!(matches!(
        resolver.resolve("noko/fixture-read"),
        Err(PluginResolutionError::RegistrationUnavailable)
    ));
    fixture.disable(&fixture.user, "stale");
    assert_eq!(
        resolved(resolver.resolve("noko/fixture-read")).plugin_id(),
        &id("valid")
    );
}

#[test]
fn two_distinct_actions_in_one_manifest_cannot_share_a_workflow_id() {
    let parsed = PluginManifest::parse(
        r#"
id = "gmail"
name = "Synthetic duplicate actions fixture"
version = "1.0.0"

[[actions]]
name = "read"
executable = "noko-gmail-reader"
workflow_ids = ["noko/gmail-read"]

[[actions]]
name = "another-action"
executable = "noko-gmail-reader"
workflow_ids = ["noko/gmail-read"]
"#,
    );
    assert_eq!(
        parsed,
        Err(ManifestError::Duplicate {
            field: "actions.workflow_ids"
        })
    );
}

#[test]
fn command_resolution_is_unambiguous_and_pinned() {
    let fixture = Fixture::new();
    let command = "[[commands]]\nname='example-cli'\nexecutable='bin/inspect'\nargs=['fixed']\n";
    let manifest_one = format!("{}{}", manifest("command-one", "one"), command);
    let manifest_two = format!("{}{}", manifest("command-two", "two"), command);
    let root = fixture.link(&fixture.user, "command-one", &manifest_one);
    fixture.link(&fixture.project, "command-two", &manifest_two);
    let stores = fixture.stores();
    let resolver = PluginResolver::new(&stores, &fixture.admission);
    for name in ["apple-reader", "kaiba", "monja-cli", "noko", "all", "local"] {
        assert!(matches!(
            resolver.resolve_command(name),
            Err(PluginResolutionError::ExcludedIdentifier)
        ));
    }
    assert!(matches!(
        resolver.resolve_command("Bad"),
        Err(PluginResolutionError::InvalidIdentifier)
    ));
    assert!(matches!(
        resolver.resolve_command("example-cli"),
        Err(PluginResolutionError::AmbiguousBinding)
    ));
    fixture.disable(&fixture.project, "command-two");
    let result = resolver.resolve_command("example-cli").unwrap();
    assert_eq!(result.plugin_id(), &id("command-one"));
    assert_eq!(result.pinned_executable(), root.join("bin/inspect"));
    assert_eq!(result.command().args, ["fixed"]);
    result.require_current().unwrap();
    assert!(matches!(
        resolver.resolve_command("unknown"),
        Err(PluginResolutionError::NotFound)
    ));
    let no_commands = PluginManifest::parse(&manifest("empty", "empty")).unwrap();
    assert_eq!(
        noko_plugin::resolution::require_command_support(&no_commands),
        Err(PluginResolutionError::CommandNotSupported)
    );
    assert_eq!(
        noko_plugin::resolution::require_command_support(
            &PluginManifest::parse(&manifest_one).unwrap()
        ),
        Ok(())
    );
}

#[test]
fn command_resolution_disabled_unavailable_and_approved_binary() {
    let fixture = Fixture::new();
    let input = format!(
        "{}[[commands]]\nname='reader'\nexecutable='noko-reader'\n",
        manifest("reader-plugin", "reader")
    );
    let root = fixture.link(&fixture.user, "reader-plugin", &input);
    let stores = fixture.stores();
    let resolver = PluginResolver::new(&stores, &fixture.admission);
    let resolved = resolver.resolve_command("reader").unwrap();
    assert_eq!(
        resolved.pinned_executable(),
        fixture.approved.join("noko-reader")
    );
    assert_eq!(
        resolved.storage_paths(),
        &fixture.user.paths(&id("reader-plugin"))
    );
    fixture.disable(&fixture.user, "reader-plugin");
    assert!(matches!(
        resolver.resolve_command("reader"),
        Err(PluginResolutionError::Disabled)
    ));
    PluginLifecycle::new(&fixture.user, &fixture.admission)
        .enable(&id("reader-plugin"), now())
        .unwrap();
    fs::write(root.join(MANIFEST_FILE), "changed").unwrap();
    assert!(matches!(
        resolver.resolve_command("reader"),
        Err(PluginResolutionError::RegistrationUnavailable)
    ));
}

/// Covers PluginSystem.lean `resolveExecTarget` active and ambiguous selection.
#[test]
fn available_command_candidates_are_scoped_suppressed_and_ambiguous() {
    use noko_plugin::resolution::{AvailableCommandPackage, ResolvedExecTarget};
    let fixture = Fixture::new();
    let text = |id| {
        format!(
            "{}[[commands]]\nname='reader'\nexecutable='bin/inspect'\n",
            manifest(id, id)
        )
    };
    let first = PluginManifest::parse(&text("available-one")).unwrap();
    let second = PluginManifest::parse(&text("available-two")).unwrap();
    let stores = fixture.stores();
    let resolver = PluginResolver::new(&stores, &fixture.admission);
    let one = AvailableCommandPackage {
        store: &fixture.user,
        manifest: &first,
        auto_install_suppressed: false,
    };
    let two = AvailableCommandPackage {
        store: &fixture.project,
        manifest: &second,
        auto_install_suppressed: false,
    };
    let candidates = [one, two];
    assert!(matches!(
        resolver.resolve_command_with_available("reader", &candidates),
        Err(PluginResolutionError::AmbiguousBinding)
    ));
    assert!(matches!(
        resolver.resolve_command_with_available("reader", &candidates[..1]),
        Ok(ResolvedExecTarget::Available { .. })
    ));
    fixture.link(&fixture.user, "available-one", &text("available-one"));
    assert!(matches!(
        resolver.resolve_command_with_available("reader", &candidates),
        Err(PluginResolutionError::AmbiguousBinding)
    ));
    fixture.disable(&fixture.user, "available-one");
    assert!(matches!(
        resolver.resolve_command_with_available("reader", &candidates[..1]),
        Err(PluginResolutionError::Disabled)
    ));
    let suppressed = [AvailableCommandPackage {
        store: &fixture.project,
        manifest: &second,
        auto_install_suppressed: true,
    }];
    assert!(matches!(
        resolver.resolve_command_with_available("reader", &suppressed),
        Err(PluginResolutionError::Disabled)
    ));
}
