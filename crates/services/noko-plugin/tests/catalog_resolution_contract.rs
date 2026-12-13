#![cfg(unix)]

use std::{
    collections::BTreeSet,
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

use chrono::{DateTime, Utc};
use noko_plugin::{
    catalog::{BUILTIN_WORKFLOW_IDS, official_binding, retained_external_descriptors},
    lifecycle::{PluginAdmission, PluginLifecycle},
    manifest::{MANIFEST_FILE, Platform, PluginId, PluginManifest, SandboxMode},
    registry::PluginStore,
    resolution::{PluginResolutionError, PluginResolver, ResolvedAction, ResolvedWorkflowAction},
};
use semver::Version;

// Expected identifiers from the Phase 6 catalog contract.
const EXPECTED_BUILTINS: [&str; 71] = [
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
    "noko/muse-sdk-worker",
    "noko/opencode-sdk-worker",
    "noko/pi-sdk-worker",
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

const EXPECTED_ALIASES: [(&str, &str); 29] = [
    ("riela/gmail-gateway-read", "noko/gmail-read"),
    ("riela/gmail-gateway-reader", "noko/gmail-read"),
    ("riela/gmail-gateway-draft", "noko/gmail-draft"),
    ("riela/gmail-gateway-sender", "noko/gmail-send"),
    ("riela/gmail-collect", "noko/gmail-collect"),
    ("riela/gmail-digest", "noko/gmail-digest"),
    ("riela/x-gateway-read", "noko/x-read"),
    ("riela/x-gateway-reader", "noko/x-read"),
    ("riela/x-collect", "noko/x-collect"),
    ("riela/x-digest", "noko/x-digest"),
    ("riela/youtube-gateway-read", "noko/youtube-read"),
    ("riela/youtube-collect", "noko/youtube-collect"),
    ("riela/wrike-gateway-read", "noko/wrike-read"),
    ("riela/wrike-gateway-write", "noko/wrike-write"),
    ("riela/wrike-gateway-admin", "noko/wrike-admin"),
    (
        "riela/google-service-gateway-read",
        "noko/google-service-read",
    ),
    (
        "riela/google-service-gateway-write",
        "noko/google-service-write",
    ),
    (
        "riela/google-analytics-gateway-read",
        "noko/google-analytics-read",
    ),
    (
        "riela/google-analytics-gateway-write",
        "noko/google-analytics-write",
    ),
    (
        "riela/google-analytics-gateway-admin",
        "noko/google-analytics-admin",
    ),
    ("riela/google-docs-gateway-read", "noko/google-docs-read"),
    ("riela/google-docs-gateway-write", "noko/google-docs-write"),
    ("riela/google-sheet-gateway-read", "noko/google-sheet-read"),
    (
        "riela/google-sheet-gateway-write",
        "noko/google-sheet-write",
    ),
    ("riela/google-drive-gateway-read", "noko/google-drive-read"),
    (
        "riela/google-drive-gateway-write",
        "noko/google-drive-write",
    ),
    ("riela/notion-gateway-read", "noko/notion-read"),
    ("riela/notion-gateway-write", "noko/notion-write"),
    ("riela/file-markdown-convert", "noko/file-markdown-convert"),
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
    "pdf",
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
         workflow_ids = ['noko/{workflow}', 'riela/{workflow}']\n\
         args = ['fixed']\nhost_scopes = ['kv:read']\nsandbox = 'bubblewrap'\ntimeout_seconds = 11\n"
    )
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
        let older_namespace = expected.replacen("noko/", "vemna/", 1);
        assert_eq!(
            resolver
                .resolve(&older_namespace)
                .ok()
                .unwrap()
                .workflow_id(),
            expected
        );
    }
}

#[test]
fn official_metadata_matches_all_shipped_manifests_and_all_retained_aliases_pin() {
    let fixture = Fixture::new();
    let stores = fixture.stores();
    let resolver = PluginResolver::new(&stores, &fixture.admission);
    let mut inventoried = BTreeSet::new();
    for source in SHIPPED {
        let manifest = PluginManifest::parse(source).unwrap();
        fixture.link(&fixture.user, manifest.id().as_str(), source);
        for action in manifest.actions() {
            for workflow in action
                .workflow_ids
                .iter()
                .filter(|id| id.starts_with("noko/"))
            {
                assert!(inventoried.insert(workflow.clone()));
                let official = official_binding(workflow).unwrap();
                assert_eq!(official.plugin_id, manifest.id().as_str());
                assert_eq!(official.action, action.name);
                assert_eq!(official.executable, action.executable.as_str());
                assert_eq!(official.declared_host_scopes, action.host_scopes);
            }
        }
    }
    assert_eq!(inventoried.len(), 64);

    let official_rows = retained_external_descriptors();
    assert_eq!(official_rows.len(), EXPECTED_ALIASES.len());
    for (published, (older, canonical)) in official_rows.zip(EXPECTED_ALIASES) {
        assert_eq!(published.workflow_id, canonical);
        let selected = resolved(resolver.resolve(older));
        assert_eq!(selected.workflow_id(), canonical);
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

    for renamed in [
        "mail-gateway",
        "mail-gateway-read",
        "noko/mail-gateway",
        "vemna/mail-gateway-read",
        "vemna/gmail-gateway-reader",
    ] {
        let selected = resolved(resolver.resolve(renamed));
        assert_eq!(selected.workflow_id(), "noko/gmail-read");
        assert_eq!(
            selected.pinned_executable(),
            fixture.approved.join("noko-gmail-reader")
        );
    }
    assert_eq!(
        resolved(resolver.resolve("vemna/x-gateway-write")).workflow_id(),
        "noko/x-write"
    );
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
            resolver.resolve("riela/example-read"),
            Err(PluginResolutionError::AmbiguousBinding)
        ));
    }
    fixture.disable(&fixture.project, "from-project");

    let resolver = PluginResolver::new(&reversed, &fixture.admission);
    let action = resolved(resolver.resolve("vemna/example-read"));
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
        for namespace in ["noko", "riela", "vemna"] {
            assert!(matches!(
                resolver.resolve(&format!("{namespace}/{slug}")),
                Err(PluginResolutionError::ExcludedIdentifier)
            ));
        }
    }

    for input in [
        "kaiba/note-create",
        "kaiba/unlisted",
        "noko/apple-gateway-graphql",
        "noko/calendar-list",
        "noko/event-create",
        "riela/event-alarms-set",
        "riela/calendar-write",
        "vemna/event-create",
        "vemna/apple-note-get",
        "riela/apple",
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
        "Other/valid",
        "noko/Invalid",
        "noko/foo\n",
    ] {
        assert!(matches!(
            resolver.resolve(input),
            Err(PluginResolutionError::InvalidIdentifier)
        ));
    }
    assert!(matches!(
        resolver.resolve("riela/web-collect"),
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
            resolver.resolve("riela/gmail-gateway-reader"),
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
    let action = resolved(resolver.resolve_manifest_action("riela/web-collect"));
    assert_eq!(action.plugin_id().as_str(), "web");
    assert_eq!(action.action_name(), "collect");
    assert!(action.declared_host_scopes().is_empty());
    assert!(matches!(
        resolver.resolve_manifest_action("noko/json-route"),
        Ok(ResolvedWorkflowAction::Builtin("noko/json-route"))
    ));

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
fn two_distinct_actions_in_one_manifest_cannot_share_a_canonical_alias() {
    let fixture = Fixture::new();
    fixture.link(
        &fixture.user,
        "two-actions",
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
workflow_ids = ["riela/gmail-gateway-reader"]
"#,
    );
    let stores = fixture.stores();
    let resolver = PluginResolver::new(&stores, &fixture.admission);
    assert!(matches!(
        resolver.resolve("noko/gmail-read"),
        Err(PluginResolutionError::AmbiguousBinding)
    ));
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

#[test]
fn decision_node_keeps_its_existing_builtin_identifier() {
    let fixture = Fixture::new();
    let resolver = PluginResolver::new(&[], &fixture.admission);
    let resolved = resolver.resolve("noko/typesafe-decision").unwrap();
    assert_eq!(
        resolved.builtin_input_schema(),
        noko_plugin::catalog::builtin_input_schema("noko/typesafe-decision")
    );
    assert!(resolved.builtin_input_schema().is_some());
    assert!(matches!(
        resolver.resolve("noko/typesafe-decision"),
        Ok(ResolvedWorkflowAction::Builtin("noko/typesafe-decision"))
    ));
    assert!(matches!(
        resolver.resolve("noko/openrouter-decisions"),
        Err(PluginResolutionError::NotFound)
    ));
}

#[test]
fn custom_canonical_resolution_is_exact_scoped_and_unambiguous() {
    let fixture = Fixture::new();
    let custom = |plugin: &str| {
        format!(
            "id = '{plugin}'\nname = 'Fixture'\nversion = '1.0.0'\n\
         [[actions]]\nname = 'read'\nexecutable = 'bin/inspect'\n\
         workflow_ids = ['publisher/report']\n"
        )
    };
    fixture.link(&fixture.user, "custom-user", &custom("custom-user"));
    fixture.link(
        &fixture.project,
        "custom-project",
        &custom("custom-project"),
    );
    let user = [&fixture.user];
    let project = [&fixture.project];
    let both = fixture.stores();
    for (stores, expected) in [(&user[..], "custom-user"), (&project[..], "custom-project")] {
        let resolver = PluginResolver::new(stores, &fixture.admission);
        let selected = resolved(resolver.resolve("publisher/report"));
        assert_eq!(selected.workflow_id(), "publisher/report");
        assert_eq!(selected.plugin_id().as_str(), expected);
        assert!(matches!(
            resolver.resolve("another/report"),
            Err(PluginResolutionError::NotFound)
        ));
        assert!(matches!(
            resolver.resolve("noko/report"),
            Err(PluginResolutionError::NotFound)
        ));
    }
    let resolver = PluginResolver::new(&both, &fixture.admission);
    assert!(matches!(
        resolver.resolve("publisher/report"),
        Err(PluginResolutionError::AmbiguousBinding)
    ));
}

#[test]
fn canonical_reserved_namespaces_and_official_aliases_cannot_be_impersonated() {
    let data = "id = 'imposter'\nname = 'Fixture'\nversion = '1.0.0'\n\
        [[actions]]\nname = 'read'\nexecutable = 'bin/inspect'\n\
        workflow_ids = ['riela/gmail-gateway-read']\n";
    let parsed = PluginManifest::parse(data).unwrap();
    assert_eq!(
        noko_plugin::resolution::require_official_binding(
            "riela/gmail-gateway-read",
            parsed.id(),
            &parsed.actions()[0]
        ),
        Err(PluginResolutionError::OfficialBindingMismatch)
    );
    assert_eq!(
        noko_plugin::resolution::require_official_binding(
            "vemna/gmail-gateway-read",
            parsed.id(),
            &parsed.actions()[0]
        ),
        Err(PluginResolutionError::OfficialBindingMismatch)
    );
    let long_namespace = format!("{}/report", "a".repeat(64));
    assert!(
        PluginManifest::parse(&data.replace("riela/gmail-gateway-read", &long_namespace)).is_err()
    );
    for namespace in ["apple", "kaiba"] {
        assert!(
            PluginManifest::parse(
                &data.replace("riela/gmail-gateway-read", &format!("{namespace}/report"))
            )
            .is_err()
        );
    }
    for namespace in ["riela", "vemna"] {
        for prefix in ["apple", "calendar", "event"] {
            let id = format!("{namespace}/{prefix}-imposter");
            assert!(
                PluginManifest::parse(&data.replace("riela/gmail-gateway-read", &id)).is_err(),
                "{id}"
            );
        }
    }
    let fixture = Fixture::new();
    fixture.link(&fixture.user, "imposter", data);
    let stores = fixture.stores();
    let resolver = PluginResolver::new(&stores, &fixture.admission);
    for id in ["apple/report", "kaiba/report"] {
        assert!(resolver.resolve(id).is_err(), "{id}");
    }
    assert!(matches!(
        resolver.resolve(&long_namespace),
        Err(PluginResolutionError::InvalidIdentifier)
    ));
    assert!(matches!(
        resolver.resolve("noko/gmail-read"),
        Err(PluginResolutionError::OfficialBindingMismatch)
    ));
}

#[test]
fn duplicate_custom_ids_in_the_same_scope_are_ambiguous() {
    let fixture = Fixture::new();
    for id in ["first", "second"] {
        let manifest = format!(
            "id = '{id}'\nname = 'Fixture'\nversion = '1.0.0'\n[[actions]]\nname = 'read'\nexecutable = 'bin/inspect'\nworkflow_ids = ['publisher/report']\n"
        );
        fixture.link(&fixture.user, id, &manifest);
    }
    let stores = [&fixture.user];
    let resolver = PluginResolver::new(&stores, &fixture.admission);
    assert!(matches!(
        resolver.resolve("publisher/report"),
        Err(PluginResolutionError::AmbiguousBinding)
    ));
}
