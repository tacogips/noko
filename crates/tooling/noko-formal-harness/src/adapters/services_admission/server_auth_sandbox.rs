use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "readQueries",
        kind: AdapterKind::Exempt(Exemption::ModelFixture),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "adminMutations",
        kind: AdapterKind::Exempt(Exemption::ModelFixture),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "operateMutations",
        kind: AdapterKind::Exempt(Exemption::ModelFixture),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "checkRequestGate",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-server",
            item: "noko_server::admit",
            why: "noko_server::admit: The decision is coupled to HTTP headers, route classification, body limits and decoded paths; the model exposes symbolic booleans and components. A matching boolean predicate requires extracting and parameterizing that subset.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "dispatchBearer",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-server",
            item: "noko_server::plugin_ingress::PluginIngress::dispatch_http",
            why: "noko_server::plugin_ingress::PluginIngress::dispatch_http: Dispatch consults the live invocation registry and clock, returning an authenticated principal; a model over symbolic string lists requires separating registry and clock access from the decision.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "validateSandboxPolicy",
        kind: AdapterKind::Relational {
            call: validate_policy,
            relation: equal_policy,
            why: "The modeled relative paths are rooted in a fresh filesystem fixture with matching host control paths.",
        },
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "appleCliVerified",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-sandbox",
            item: "noko_sandbox::container_run::apple::AppleContainerAdmission::verify_cli",
            why: "noko_sandbox::container_run::apple::AppleContainerAdmission::verify_cli: Verification couples path canonicalization, identity and executable checks with process output; a modeled evidence predicate requires separating filesystem and subprocess effects.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "appleLaunchAllowed",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-sandbox",
            item: "noko_sandbox::container_run::apple::launch::run",
            why: "noko_sandbox::container_run::apple::launch::run: Launch admission rebinds custody and executable identity as part of process setup; a model-only decision requires separating filesystem and process effects.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "dispatchContainer",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-sandbox",
            item: "noko_sandbox::container_run::apple::launch::run",
            why: "noko_sandbox::container_run::apple::launch::run: Dispatch combines filesystem custody and identity verification with process execution; exposing modeled guard outcomes requires separating those effects.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "checkEnvelopeLimit",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-server",
            item: "noko_server::application::bounded_body",
            why: "noko_server::application::bounded_body: Body limit checking is inline in asynchronous frame streaming; a model envelope predicate requires separating the count decision from stream I/O and report decoding.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "policyAllowsPluginBinary",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-sandbox",
            item: "noko_sandbox::plugin_projection::resolve_plugin_projection",
            why: "noko_sandbox::plugin_projection::resolve_plugin_projection performs allow, deny and tier checks inline while validating candidate names and filesystem identities. Isolating the modeled predicate requires extracting the decision from the projection and identity checks.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "mergeSandboxPluginPolicy",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-sandbox",
            item: "noko_orchestrator::resolver::effective_policy",
            why: "noko_orchestrator::resolver::effective_policy publicly merges three TopicSandboxCeiling values, but does not evaluate the model’s executable and tier authorization. That authorization is inline in noko_sandbox::plugin_projection::resolve_plugin_projection; exposing the complete boolean needs extraction from candidate and filesystem validation.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "sandboxEnforcementValid",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-sandbox",
            item: "noko_sandbox::plugin_launch::prepare_backend",
            why: "noko_sandbox::plugin_launch::prepare_backend selects platform-specific invocation preparation, not a boolean over writable-no-exec and auto-install facts; extracting the modeled decision requires separating enforcement facts from backend preparation.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "sandboxCanExecPluginBinary",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-sandbox",
            item: "noko_sandbox::plugin_launch::{prepare_backend,require_executable}",
            why: "noko_sandbox::plugin_launch::{prepare_backend,require_executable} couple platform invocation and filesystem identity to execution; exposing the modeled policy and writable-directory decision requires separating selection and filesystem effects.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "beginCeremony",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-server",
            item: "noko_server::passkeys::PasskeyService::begin_registration",
            why: "noko_server::passkeys::PasskeyService::begin_registration: Registration combines user store reads, WebAuthn challenge creation and runtime-generated ceremony IDs; modeling caller-provided IDs requires separating state and challenge effects.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "finishCeremony",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-server",
            item: "noko_server::passkeys::PasskeyService::finish_registration",
            why: "noko_server::passkeys::PasskeyService::finish_registration: Completion consumes runtime ceremony state and verifies a WebAuthn response before storing credentials; a symbolic state transition requires separating verification and storage effects.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "beginDevice",
        kind: AdapterKind::Relational {
            call: begin_device,
            relation: equal_policy,
            why: "Fresh-store generated identifiers are projected to the model identifier after the real operation succeeds.",
        },
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "revokeUser",
        kind: AdapterKind::Relational {
            call: revoke_user,
            relation: user_revocation_relation,
            why: "Revoked users are compared as sets because the model appends duplicates while the store is idempotent; UUIDs are projected to names.",
        },
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "revokeCredential",
        kind: AdapterKind::KnownDivergence {
            call: revoke_missing_credential,
            relation: missing_credential_relation,
            finding: "P9-DIV-SA-A-01: the model records an unknown credential as revoked; the Rust store returns NotFound",
            applies: missing_credential_domain,
        },
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "beginSession",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-server",
            item: "noko_server::passkeys::Runtime::commit_session",
            why: "noko_server::passkeys::Runtime::commit_session: Session insertion depends on verified WebAuthn credentials and private runtime state; installing arbitrary model state requires separating verification and runtime mutation.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "isSessionValid",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-server",
            item: "noko_server::passkeys::PasskeyService::is_authenticated",
            why: "noko_server::passkeys::PasskeyService::is_authenticated: Authentication prunes runtime sessions, hashes tokens and reads enabled users and credentials; a symbolic model transition requires separating state mutation and store reads.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "tierRank",
        kind: AdapterKind::Direct { call: tier_rank },
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "appleNetworkFlag",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-sandbox",
            item: "noko_sandbox::container_run::apple::launch::run",
            why: "noko_sandbox::container_run::apple::launch::run matches admitted network mode inline while constructing CLI arguments; exposing a pure network argument decision requires separating construction from launch and policy admission.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "settleApple",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-sandbox",
            item: "noko_sandbox::container_run::apple::launch::cleanup",
            why: "noko_sandbox::container_run::apple::launch::cleanup checks stop, delete, list and exact-name results inline; a pure outcome requires separating evidence decisions from process invocation.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "selectBackend",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-sandbox",
            item: "noko_sandbox::plugin_launch::prepare_backend",
            why: "noko_sandbox::plugin_launch::prepare_backend combines platform probing with actual backend preparation; a modeled backend decision requires separating those effects.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "containerRuntimeAdmitted",
        kind: AdapterKind::Direct {
            call: container_runtime_admitted,
        },
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "mountlessAdmitted",
        kind: AdapterKind::Direct {
            call: mountless_admitted,
        },
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "seccompAllowSyscall",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-sandbox",
            item: "noko_sandbox::bubblewrap::seccomp::{filter,encoded_filter}",
            why: "noko_sandbox::bubblewrap::seccomp::{filter,encoded_filter} constructs BPF instructions and seccomp_file writes a sealed memfd. A modeled Boolean syscall decision requires extracting syscall policy or evaluating the generated BPF, not a thin re-export.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "appleMountsAdmitted",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-sandbox",
            item: "noko_sandbox::container_run::apple::stage::validate",
            why: "noko_sandbox::container_run::apple::stage::validate and policy::paths::overlaps check admitted physical paths and plugin roots; a modeled path-list decision requires separating identity-backed admission from path checks.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "authorizeDocument",
        kind: AdapterKind::Direct {
            call: authorize_document,
        },
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "scopeRank",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "scopeAllows",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "scopeAllows",
        kind: AdapterKind::Direct { call: scope_allows },
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "requiredScope",
        kind: AdapterKind::Direct {
            call: required_scope,
        },
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "authorizeField",
        kind: AdapterKind::Direct {
            call: authorize_field,
        },
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "safeComponent",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-server",
            item: "noko_server::decode_path",
            why: "noko_server::decode_path rejects forbidden bytes and dot components inline while percent-decoding an entire path; a decoded-component predicate requires extraction from whole-path parsing.",
        }),
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "safeEnvironment",
        kind: AdapterKind::Relational {
            call: safe_environment,
            relation: safe_environment_implication,
            why: "Rust's public grant-name check adds restrictions; every name it accepts must be safe in the model.",
        },
    },
    AdapterEntry {
        module: "Services.ServerAuthSandbox",
        function: "overlaps",
        kind: AdapterKind::Relational {
            call: super::sandbox_overlap::overlap,
            relation: |_, actual, expected| actual == expected,
            why: "A local fixture projects credential/write policy admission on canonical components with no aliases; physical aliases and inode identity remain outside the model domain.",
        },
    },
];

fn variant<'a>(args: &'a Value, key: &str) -> Result<&'a str, AdapterError> {
    let v = args
        .get(key)
        .ok_or_else(|| AdapterError::Decode(key.into()))?;
    crate::canon::exact_keys(v, &["kind", "fields"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    crate::canon::exact_keys(&v["fields"], &[]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    v["kind"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn keys(args: &Value, expected: &[&str]) -> Result<(), AdapterError> {
    crate::canon::exact_keys(args, expected)
        .map(|_| ())
        .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn scope(args: &Value, key: &str) -> Result<noko_graphql::Scope, AdapterError> {
    match variant(args, key)? {
        "read" => Ok(noko_graphql::Scope::Read),
        "operate" => Ok(noko_graphql::Scope::Operate),
        "admin" => Ok(noko_graphql::Scope::Admin),
        _ => Err(AdapterError::Decode(key.into())),
    }
}
fn scope_allows(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["granted", "required"])?;
    Ok(json!(
        scope(args, "granted")?.allows(scope(args, "required")?)
    ))
}
fn required_scope(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["root", "field"])?;
    let root = match variant(args, "root")? {
        "query" => noko_graphql::RootKind::Query,
        "mutation" => noko_graphql::RootKind::Mutation,
        _ => return Err(AdapterError::Decode("root".into())),
    };
    let field = args["field"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("field".into()))?;
    Ok(match noko_graphql::required_scope(root, field) {
        None => Value::Null,
        Some(s) => {
            json!({"kind": match s { noko_graphql::Scope::Read => "read", noko_graphql::Scope::Operate => "operate", noko_graphql::Scope::Admin => "admin" }, "fields": {}})
        }
    })
}
fn container_runtime_admitted(args: &Value) -> Result<Value, AdapterError> {
    use noko_sandbox::{ContainerRuntime, HostOs};
    keys(args, &["rt", "os", "appleAdmitted"])?;
    let rt = match variant(args, "rt")? {
        "docker" => ContainerRuntime::Docker,
        "podman" => ContainerRuntime::Podman,
        "appleContainer" => ContainerRuntime::AppleContainer,
        _ => return Err(AdapterError::Decode("rt".into())),
    };
    let os = match variant(args, "os")? {
        "macos" => HostOs::Macos,
        "linux" => HostOs::Linux,
        "other" => HostOs::Other,
        _ => return Err(AdapterError::Decode("os".into())),
    };
    let admitted = args["appleAdmitted"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("appleAdmitted".into()))?;
    Ok(json!(noko_sandbox::container_runtime_admitted(
        rt, os, admitted
    )))
}

fn mountless_admitted(args: &Value) -> Result<Value, AdapterError> {
    use noko_sandbox::{ContainerRuntime, HostOs};
    keys(args, &["rt", "os", "hostBinds", "pluginIpc"])?;
    let rt = match variant(args, "rt")? {
        "docker" => ContainerRuntime::Docker,
        "podman" => ContainerRuntime::Podman,
        "appleContainer" => ContainerRuntime::AppleContainer,
        _ => return Err(AdapterError::Decode("rt".into())),
    };
    let os = match variant(args, "os")? {
        "macos" => HostOs::Macos,
        "linux" => HostOs::Linux,
        "other" => HostOs::Other,
        _ => return Err(AdapterError::Decode("os".into())),
    };
    let binds: usize = args["hostBinds"]
        .as_str()
        .and_then(|text| text.parse().ok())
        .ok_or_else(|| AdapterError::Decode("hostBinds".into()))?;
    let ipc = args["pluginIpc"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("pluginIpc".into()))?;
    Ok(json!(noko_sandbox::mountless_route_admitted(
        rt, os, binds, ipc
    )))
}

fn equal_policy(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}
struct Fixture(std::path::PathBuf);
impl Fixture {
    fn new() -> Result<Self, AdapterError> {
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        for _ in 0..100 {
            let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let path = std::path::PathBuf::from("/tmp")
                .join(format!("noko-formal-sa-{}-{n}", std::process::id()));
            match std::fs::create_dir(&path) {
                Ok(()) => {
                    let canonical = path
                        .canonicalize()
                        .map_err(|e| AdapterError::Rust(e.to_string()))?;
                    return Ok(Self(canonical));
                }
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(AdapterError::Rust(e.to_string())),
            }
        }
        Err(AdapterError::Rust("could not allocate fixture".into()))
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}
fn validate_policy(args: &Value) -> Result<Value, AdapterError> {
    use noko_sandbox::{
        HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy,
    };
    keys(args, &["p"])?;
    let p = &args["p"];
    keys(
        p,
        &[
            "readPaths",
            "writePaths",
            "credentialPaths",
            "workingDir",
            "reservedPaths",
            "controlSocket",
            "operatorPath",
            "apiAuthPath",
            "webAuthPath",
            "environment",
        ],
    )?;
    let fixture_owners = p["controlSocket"] == json!(["app", "control.sock"])
        && p["operatorPath"] == json!(["app", "operator"])
        && p["apiAuthPath"] == json!(["app", "api-auth"])
        && p["webAuthPath"] == json!(["home", ".noko", "web-auth"]);
    let example_owners = p["controlSocket"] == json!(["socket"])
        && p["operatorPath"] == json!(["operator"])
        && p["apiAuthPath"] == json!(["api"])
        && p["webAuthPath"] == json!(["web"]);
    let working = p["workingDir"]
        .as_array()
        .ok_or_else(|| AdapterError::Domain("working path".into()))?;
    let valid_work = working == &vec![json!("app")]
        || working == &vec![json!("home"), json!(".noko")]
        || (working.len() == 1
            && working[0].as_str().is_some_and(|w| {
                w.starts_with("work") && w[4..].bytes().all(|b| b.is_ascii_digit()) && w.len() <= 9
            }));
    let valid_paths =
        |v: &Value| *v == json!([]) || *v == json!([["data"]]) || *v == json!([["app", "plugin"]]);
    if !valid_work
        || !valid_paths(&p["readPaths"])
        || !valid_paths(&p["writePaths"])
        || !valid_paths(&p["credentialPaths"])
        || !(p["reservedPaths"] == json!([])
            || p["reservedPaths"] == json!([["app", "plugin", "plugin-api.sock"]]))
        || ![
            json!([]),
            json!(["LD_PRELOAD"]),
            json!(["DYLD_INSERT_LIBRARIES"]),
            json!(["SAFE_KEY"]),
        ]
        .contains(&p["environment"])
        || !(example_owners || fixture_owners)
    {
        return Err(AdapterError::Domain(
            "unsupported sandbox policy fixture".into(),
        ));
    }
    let fixture = Fixture::new()?;
    let root = &fixture.0;
    let path = |parts: &Value| -> std::path::PathBuf {
        parts
            .as_array()
            .into_iter()
            .flatten()
            .fold(root.clone(), |path, part| {
                path.join(part.as_str().unwrap_or_default())
            })
    };
    let paths = |name: &str| -> Vec<std::path::PathBuf> {
        p[name]
            .as_array()
            .into_iter()
            .flatten()
            .map(&path)
            .collect()
    };
    for dir in [
        root.join("app/plugin"),
        root.join("home/.noko"),
        root.join("state"),
        root.join("data"),
        path(&p["workingDir"]),
    ] {
        std::fs::create_dir_all(dir).map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let host = HostPaths {
        app_root: root.join("app"),
        owner_home: root.join("home"),
        state_dir: root.join("state"),
    };
    let policy = SandboxPolicy {
        backend: SandboxBackend::Auto,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: path(&p["workingDir"]),
        read_paths: paths("readPaths"),
        write_paths: paths("writePaths"),
        deny_write_paths: Vec::new(),
        credential_paths: paths("credentialPaths"),
        environment: p["environment"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .map(|key| (key.to_owned(), "fixture".to_owned()))
            .collect(),
    };
    Ok(json!(
        noko_sandbox::validate_sandbox_policy(&policy, &host).is_ok()
    ))
}

fn revoke_user(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["s", "user"])?;
    let name = args["user"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("user".into()))?;
    if name.is_empty() || name.len() > 50 || !name.bytes().all(|b| b.is_ascii_alphanumeric()) {
        return Err(AdapterError::Domain("fixture user required".into()));
    }
    let empty =
        json!({"ceremonies":[],"deviceCodes":[],"sessions":[],"revokedUsers":[],"revokedCreds":[]});
    let mut existing = empty.clone();
    existing["revokedUsers"] = json!([name]);
    if args["s"] != empty && args["s"] != existing {
        return Err(AdapterError::Domain("unsupported store state".into()));
    }
    let fixture = Fixture::new()?;
    let service = noko_server::passkeys::PasskeyService::new(&fixture.0, "https://localhost")
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let user = service
        .provision_user(name)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    if args["s"]["revokedUsers"] == json!([name]) {
        service
            .revoke_user(user.id)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    service
        .revoke_user(user.id)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let users = service
        .users()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let revoked: Vec<_> = users
        .iter()
        .filter(|u| !u.enabled)
        .map(|u| u.name.clone())
        .collect();
    Ok(
        json!({"ceremonies":[],"deviceCodes":[],"sessions":[],"revokedUsers":revoked,"revokedCreds":[]}),
    )
}

fn user_revocation_relation(_: &Value, actual: &Value, expected: &Value) -> bool {
    let Some(users) = expected.get("revokedUsers").and_then(Value::as_array) else {
        return false;
    };
    let mut unique = Vec::new();
    for user in users {
        if !unique.contains(user) {
            unique.push(user.clone());
        }
    }
    let mut normalized = expected.clone();
    normalized["revokedUsers"] = json!(unique);
    actual == &normalized
}

fn safe_environment(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["key"])?;
    let key = args["key"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("key".into()))?;
    Ok(json!(noko_sandbox::granted_environment_name_allowed(key)))
}
fn safe_environment_implication(_: &Value, actual: &Value, expected: &Value) -> bool {
    matches!(
        (actual.as_bool(), expected.as_bool()),
        (Some(false), Some(_)) | (Some(true), Some(true))
    )
}

fn authorize_field(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["granted", "root", "field"])?;
    let granted = scope(args, "granted")?;
    let root = match variant(args, "root")? {
        "query" => noko_graphql::RootKind::Query,
        "mutation" => noko_graphql::RootKind::Mutation,
        _ => return Err(AdapterError::Decode("root".into())),
    };
    let field = args["field"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("field".into()))?;
    Ok(json!(
        noko_graphql::authorize_roots([(root, field)], granted, &noko_graphql::AllRootScopePolicy)
            .is_ok()
    ))
}

fn authorize_document(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["granted", "ops"])?;
    let granted = scope(args, "granted")?;
    let ops = args["ops"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("ops".into()))?;
    let mut roots = Vec::new();
    for op in ops {
        let pair = op
            .as_array()
            .filter(|p| p.len() == 2)
            .ok_or_else(|| AdapterError::Decode("operation".into()))?;
        let wrapper = json!({"root":pair[0]});
        let root = match variant(&wrapper, "root")? {
            "query" => noko_graphql::RootKind::Query,
            "mutation" => noko_graphql::RootKind::Mutation,
            _ => return Err(AdapterError::Decode("root".into())),
        };
        let fields = pair[1]
            .as_array()
            .ok_or_else(|| AdapterError::Decode("fields".into()))?;
        for field in fields {
            roots.push((
                root,
                field
                    .as_str()
                    .ok_or_else(|| AdapterError::Decode("field".into()))?,
            ));
        }
    }
    Ok(json!(
        noko_graphql::authorize_roots(roots, granted, &noko_graphql::AllRootScopePolicy).is_ok()
    ))
}

fn missing_credential_domain(args: &Value) -> bool {
    let Some(cred) = args.get("cred").and_then(Value::as_str) else {
        return false;
    };
    let empty =
        json!({"ceremonies":[],"deviceCodes":[],"sessions":[],"revokedUsers":[],"revokedCreds":[]});
    let mut existing = empty.clone();
    existing["revokedCreds"] = json!([cred]);
    !cred.is_empty()
        && cred.len() <= 50
        && cred.bytes().all(|b| b.is_ascii_alphanumeric())
        && (args["s"] == empty || args["s"] == existing)
}

fn revoke_missing_credential(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["s", "cred"])?;
    if !missing_credential_domain(args) {
        return Err(AdapterError::Domain(
            "empty store and fixture credential required".into(),
        ));
    }
    let fixture = Fixture::new()?;
    let service = noko_server::passkeys::PasskeyService::new(&fixture.0, "https://localhost")
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    match service.revoke_credential(
        args["cred"]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("cred".into()))?,
    ) {
        Err(noko_server::passkeys::PasskeyError::NotFound) => Ok(json!({"notFound":true})),
        Ok(()) => Ok(json!({"notFound":false})),
        Err(e) => Err(AdapterError::Rust(e.to_string())),
    }
}
fn missing_credential_relation(args: &Value, actual: &Value, expected: &Value) -> bool {
    let mut result = args["s"].clone();
    let mut revoked = vec![args["cred"].clone()];
    if let Some(existing) = args["s"]["revokedCreds"].as_array() {
        revoked.extend(existing.iter().cloned());
    }
    result["revokedCreds"] = json!(revoked);
    missing_credential_domain(args) && *actual == json!({"notFound":true}) && *expected == result
}

fn begin_device(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["s", "id"])?;
    let id = args["id"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("id".into()))?;
    let empty =
        json!({"ceremonies":[],"deviceCodes":[],"sessions":[],"revokedUsers":[],"revokedCreds":[]});
    let mut full = empty.clone();
    full["deviceCodes"] = json!(vec![id; 256]);
    if id.is_empty() || id.len() > 50 || (args["s"] != empty && args["s"] != full) {
        return Err(AdapterError::Domain("unsupported device state".into()));
    }
    let fixture = Fixture::new()?;
    let service = noko_server::passkeys::PasskeyService::new(&fixture.0, "https://localhost")
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let start = chrono::Utc::now();
    if args["s"] == full {
        for i in 0..256 {
            service
                .start_device(start + chrono::TimeDelta::seconds(i))
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
        }
        return match service.start_device(start + chrono::TimeDelta::seconds(256)) {
            Err(noko_server::passkeys::PasskeyError::Capacity) => Ok(Value::Null),
            Ok(_) => Err(AdapterError::Rust("device capacity not enforced".into())),
            Err(e) => Err(AdapterError::Rust(e.to_string())),
        };
    }
    let device = service
        .start_device(start)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    service
        .device_info(&device.id, start)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(
        json!({"ceremonies":[],"deviceCodes":[id],"sessions":[],"revokedUsers":[],"revokedCreds":[]}),
    )
}

fn tier_rank(args: &serde_json::Value) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    use noko_tasks::PluginTier;
    let tier = match args["tier"]["kind"].as_str() {
        Some("read") => PluginTier::Read,
        Some("write") => PluginTier::Write,
        Some("admin") => PluginTier::Admin,
        _ => return Err(crate::adapter::AdapterError::Decode("tier".into())),
    };
    Ok(serde_json::json!(
        noko_orchestrator::formal_hooks::tier_rank(tier).to_string()
    ))
}
