use std::time::{Duration, Instant};

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_plugin::{
    auth::{
        AuthenticatedPluginInvocation, HttpBearerDispatch, PluginAuthorizationError,
        PluginHostOperation,
    },
    invocation::{
        EntryKind, InvocationEntry, InvocationError, InvocationLease, InvocationRegistration,
        ManifestEntry, PLUGIN_BEARER_PREFIX, PluginInvocationRegistry, ScopeSet,
    },
    manifest::{PluginId, PluginManifest},
};
use noko_session::SessionId;
use zeroize::Zeroizing;

const MANIFEST: &str = r#"
id = "fixture"
name = "Fictional Invocation Fixture"
version = "1.0.0"

[[build]]
command = "cargo"

[[actions]]
name = "inspect"
executable = "bin/inspect"
host_scopes = ["kv:read", "kv:write", "owner:control"]

[[events]]
name = "on-finish"
on = ["session.completed"]
executable = "bin/inspect"
host_scopes = ["events:emit:fixture"]

[[startup]]
name = "relay"
executable = "bin/inspect"
host_scopes = ["health:read"]
"#;

fn manifest() -> PluginManifest {
    PluginManifest::parse(MANIFEST).unwrap()
}

fn id(value: &str) -> PluginId {
    PluginId::parse(value).unwrap()
}

fn session() -> SessionId {
    SessionId::new("workflow-fixture").unwrap()
}

fn registration(now: Instant, ceiling: ScopeSet) -> InvocationRegistration {
    InvocationRegistration {
        entry: InvocationEntry::for_manifest(&manifest(), ManifestEntry::Action("inspect"))
            .unwrap(),
        workflow_session_id: Some(session()),
        caller_ceiling: ceiling,
        confinement_established: true,
        expires_at: now + Duration::from_secs(30),
    }
}

fn principal(
    lease: &InvocationLease,
    registry: &PluginInvocationRegistry,
    now: Instant,
) -> AuthenticatedPluginInvocation {
    match registry.dispatch_http_bearer(Some(lease.token().expose_secret()), now) {
        HttpBearerDispatch::Plugin(principal) => principal,
        _ => panic!("issued plugin credential was rejected"),
    }
}

fn scoped<'a>(scope: &'a str, target: Option<&'a PluginId>) -> PluginHostOperation<'a> {
    PluginHostOperation::Scoped {
        required_scope: scope,
        target_plugin: target,
    }
}

#[test]
fn issuance_has_256_random_bits_and_redacts_credential_storage_and_principal_debug() {
    let now = Instant::now();
    let registry = PluginInvocationRegistry::new();
    let first = registry
        .issue(registration(now, ScopeSet::default()), now)
        .unwrap();
    let second = registry
        .issue(registration(now, ScopeSet::default()), now)
        .unwrap();
    let bearer = first.token().expose_secret();
    let suffix = bearer.strip_prefix(PLUGIN_BEARER_PREFIX).unwrap();
    assert_eq!(suffix.len(), 43);
    let mut decoded = Zeroizing::new([0; 33]);
    assert_eq!(
        URL_SAFE_NO_PAD
            .decode_slice(suffix, &mut decoded[..])
            .unwrap(),
        32
    );
    assert!(bearer != second.token().expose_secret());
    assert_ne!(first.invocation_id(), second.invocation_id());

    let principal = principal(&first, &registry, now);
    let context = principal.context(now).unwrap();
    assert_eq!(context.invocation_id(), first.invocation_id());
    assert_eq!(context.plugin_id(), &id("fixture"));
    assert_eq!(context.entry_kind(), EntryKind::Action);
    assert_eq!(context.entry_name(), "inspect");
    assert_eq!(context.workflow_session_id(), Some(&session()));
    assert!(context.confinement_established());

    for debug in [
        format!("{:?}", first.token()),
        format!("{first:?}"),
        format!("{principal:?}"),
        format!("{context:?}"),
    ] {
        assert!(!debug.contains(bearer));
        assert!(!debug.contains(PLUGIN_BEARER_PREFIX));
    }
}

#[test]
fn http_claims_forged_and_malformed_plugin_tokens_and_socket_has_no_fallback() {
    let now = Instant::now();
    let registry = PluginInvocationRegistry::new();
    let other = PluginInvocationRegistry::new();
    let foreign = other
        .issue(registration(now, ScopeSet::default()), now)
        .unwrap();
    let unknown = format!("{PLUGIN_BEARER_PREFIX}{}", "A".repeat(43));
    let noncanonical = format!("{PLUGIN_BEARER_PREFIX}{}B", "A".repeat(42));
    let malformed = "noko_plg_%%%";
    for bearer in [
        Some(PLUGIN_BEARER_PREFIX),
        Some(unknown.as_str()),
        Some(noncanonical.as_str()),
        Some(malformed),
        Some(foreign.token().expose_secret()),
    ] {
        assert!(matches!(
            registry.dispatch_http_bearer(bearer, now),
            HttpBearerDispatch::Unauthorized
        ));
        let error = registry
            .authenticate_plugin_socket(bearer, now)
            .unwrap_err();
        assert_eq!(error, PluginAuthorizationError::Unauthorized);
        assert_eq!(error.status_code(), 401);
        assert_eq!(error.to_string(), "plugin authentication required");
    }
    for raw in [
        None,
        Some("noko_ordinary_fixture"),
        Some("ordinary-fixture"),
    ] {
        assert!(matches!(
            registry.dispatch_http_bearer(raw, now),
            HttpBearerDispatch::ContinueOrdinary
        ));
        assert!(matches!(
            registry.authenticate_plugin_socket(raw, now),
            Err(PluginAuthorizationError::Unauthorized)
        ));
    }
}

#[test]
fn both_transports_require_scope_and_same_target_and_deny_owner_control() {
    let now = Instant::now();
    let registry = PluginInvocationRegistry::new();
    let ceiling = ScopeSet::new(["not-declared", "kv:read", "owner:control", "kv:read"]).unwrap();
    let lease = registry.issue(registration(now, ceiling), now).unwrap();
    let http = principal(&lease, &registry, now);
    let socket = registry
        .authenticate_plugin_socket(Some(lease.token().expose_secret()), now)
        .unwrap();
    let owner = id("fixture");
    let another = id("other-fixture");
    for current in [http, socket] {
        let ctx = current
            .authorize(scoped("kv:read", Some(&owner)), now)
            .unwrap();
        assert_eq!(
            ctx.effective_scopes().iter().collect::<Vec<_>>(),
            ["kv:read", "owner:control"]
        );
        assert_eq!(
            current.authorize(scoped("kv:read", None), now).unwrap(),
            ctx
        );
        for invalid in [
            scoped("kv:read", Some(&another)),
            scoped("kv:write", Some(&owner)),
            scoped("not-declared", Some(&owner)),
            PluginHostOperation::OwnerControl,
        ] {
            let error = current.authorize(invalid, now).unwrap_err();
            assert_eq!(error, PluginAuthorizationError::Forbidden);
            assert_eq!(error.status_code(), 403);
        }
    }

    let no_scopes = registry
        .issue(registration(now, ScopeSet::default()), now)
        .unwrap();
    let current = principal(&no_scopes, &registry, now);
    assert_eq!(
        current
            .context(now)
            .unwrap()
            .effective_scopes()
            .iter()
            .len(),
        0
    );
    assert_eq!(
        current.authorize(scoped("kv:read", Some(&owner)), now),
        Err(PluginAuthorizationError::Forbidden)
    );
}

#[test]
fn direct_revocation_and_raii_drop_invalidate_already_authenticated_principals() {
    let now = Instant::now();
    let registry = PluginInvocationRegistry::new();
    let cloned_registry = registry.clone();
    let lease = registry
        .issue(registration(now, ScopeSet::new(["kv:read"]).unwrap()), now)
        .unwrap();
    let revoked = principal(&lease, &registry, now);
    assert!(cloned_registry.revoke(lease.invocation_id()));
    assert!(!registry.revoke(lease.invocation_id()));
    assert_eq!(
        revoked.context(now),
        Err(PluginAuthorizationError::Unauthorized)
    );
    assert!(matches!(
        registry.dispatch_http_bearer(Some(lease.token().expose_secret()), now),
        HttpBearerDispatch::Unauthorized
    ));
    lease.revoke();

    let lease = registry
        .issue(registration(now, ScopeSet::new(["kv:read"]).unwrap()), now)
        .unwrap();
    let active = principal(&lease, &registry, now);
    let copied = Zeroizing::new(lease.token().expose_secret().to_owned());
    assert!(active.authorize(scoped("kv:read", None), now).is_ok());
    drop(lease);
    assert_eq!(
        active.authorize(scoped("kv:read", None), now),
        Err(PluginAuthorizationError::Unauthorized)
    );
    assert!(matches!(
        registry.dispatch_http_bearer(Some(&copied), now),
        HttpBearerDispatch::Unauthorized
    ));
    assert!(matches!(
        registry.authenticate_plugin_socket(Some(&copied), now),
        Err(PluginAuthorizationError::Unauthorized)
    ));
}

#[test]
fn exact_deadline_expires_a_lease_and_unconfined_or_expired_issuance_fails() {
    let now = Instant::now();
    let registry = PluginInvocationRegistry::new();
    let mut input = registration(now, ScopeSet::new(["kv:read"]).unwrap());
    input.confinement_established = false;
    assert_eq!(
        registry.issue(input, now).unwrap_err(),
        InvocationError::ConfinementUnavailable
    );
    let mut input = registration(now, ScopeSet::default());
    input.expires_at = now;
    assert_eq!(
        registry.issue(input, now).unwrap_err(),
        InvocationError::Expired
    );

    let ceiling = ScopeSet::new(["kv:read"]).unwrap();
    let input = registration(now, ceiling);
    let expiry = input.expires_at;
    let lease = registry.issue(input, now).unwrap();
    let active = principal(&lease, &registry, now);
    assert!(
        active
            .authorize(scoped("kv:read", None), expiry - Duration::from_millis(1))
            .is_ok()
    );
    assert_eq!(
        active.authorize(scoped("kv:read", None), expiry),
        Err(PluginAuthorizationError::Unauthorized)
    );
    assert_eq!(
        active.context(now),
        Err(PluginAuthorizationError::Unauthorized)
    );
    assert!(matches!(
        registry.dispatch_http_bearer(Some(lease.token().expose_secret()), expiry),
        HttpBearerDispatch::Unauthorized
    ));
}

#[test]
fn manifest_binding_is_exact_across_all_entry_kinds_and_build_has_no_scopes() {
    let manifest = manifest();
    let registry = PluginInvocationRegistry::new();
    let now = Instant::now();
    let ceiling = ScopeSet::new(["kv:read", "events:emit:fixture", "health:read"]).unwrap();
    for (entry, kind, name, scopes) in [
        (
            ManifestEntry::Action("inspect"),
            EntryKind::Action,
            "inspect",
            ["kv:read"].as_slice(),
        ),
        (
            ManifestEntry::Event("on-finish"),
            EntryKind::Event,
            "on-finish",
            ["events:emit:fixture"].as_slice(),
        ),
        (
            ManifestEntry::Startup("relay"),
            EntryKind::Startup,
            "relay",
            ["health:read"].as_slice(),
        ),
        (
            ManifestEntry::Build(0),
            EntryKind::Build,
            "build-0",
            [].as_slice(),
        ),
    ] {
        let lease = registry
            .issue(
                InvocationRegistration {
                    entry: InvocationEntry::for_manifest(&manifest, entry).unwrap(),
                    workflow_session_id: None,
                    caller_ceiling: ceiling.clone(),
                    confinement_established: true,
                    expires_at: now + Duration::from_secs(1),
                },
                now,
            )
            .unwrap();
        let current = principal(&lease, &registry, now).context(now).unwrap();
        assert_eq!(current.entry_kind(), kind);
        assert_eq!(current.entry_name(), name);
        assert_eq!(current.workflow_session_id(), None);
        assert_eq!(
            current.effective_scopes().iter().collect::<Vec<_>>(),
            scopes
        );
    }
    for entry in [
        ManifestEntry::Event("inspect"),
        ManifestEntry::Action("relay"),
        ManifestEntry::Build(1),
    ] {
        assert_eq!(
            InvocationEntry::for_manifest(&manifest, entry),
            Err(InvocationError::EntryNotDeclared)
        );
    }
    assert_eq!(
        ScopeSet::new(["invalid scope"]),
        Err(InvocationError::InvalidScope)
    );
}

#[cfg(unix)]
#[test]
fn resolved_action_issues_only_its_pinned_manifest_scopes() {
    use std::{fs, os::unix::fs::PermissionsExt};

    use noko_plugin::{
        lifecycle::{PluginAdmission, PluginLifecycle},
        manifest::{MANIFEST_FILE, Platform},
        registry::PluginStore,
        resolution::{PluginResolver, ResolvedWorkflowAction},
    };
    use semver::Version;

    let temporary = tempfile::tempdir().unwrap();
    let base = temporary.path().canonicalize().unwrap();
    let source = base.join("source");
    fs::create_dir_all(source.join("bin")).unwrap();
    let data = MANIFEST.replace(
        "host_scopes = [\"kv:read\", \"kv:write\", \"owner:control\"]",
        "workflow_ids = [\"noko/fixture-inspect\"]\nhost_scopes = [\"kv:read\"]",
    );
    fs::write(source.join(MANIFEST_FILE), data).unwrap();
    let executable = source.join("bin/inspect");
    fs::write(&executable, b"unexecuted fixture").unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();

    let store = PluginStore::create(&base.join("store")).unwrap();
    let admission =
        PluginAdmission::new(Platform::LinuxX64, Version::parse("1.0.0").unwrap(), None).unwrap();
    let wall_time = "2025-01-02T03:04:05Z".parse().unwrap();
    PluginLifecycle::new(&store, &admission)
        .link(&source, wall_time)
        .unwrap();
    let stores = [&store];
    let ResolvedWorkflowAction::External(action) = PluginResolver::new(&stores, &admission)
        .resolve("noko/fixture-inspect")
        .ok()
        .unwrap()
    else {
        panic!("custom fixture did not resolve to a plugin");
    };

    let now = Instant::now();
    let registry = PluginInvocationRegistry::new();
    let lease = registry
        .issue(
            InvocationRegistration {
                entry: InvocationEntry::for_resolved_action(&action),
                workflow_session_id: Some(session()),
                caller_ceiling: ScopeSet::new(["kv:read", "kv:write"]).unwrap(),
                confinement_established: true,
                expires_at: now + Duration::from_secs(30),
            },
            now,
        )
        .unwrap();
    let principal = principal(&lease, &registry, now);
    assert!(
        principal
            .authorize(scoped("kv:read", Some(&id("fixture"))), now)
            .is_ok()
    );
    assert_eq!(
        principal.authorize(scoped("kv:write", Some(&id("fixture"))), now),
        Err(PluginAuthorizationError::Forbidden)
    );
}
