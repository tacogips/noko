mod active;
mod commands;
use commands::{package_matches, resolve_exec, shadow_divergence, shadow_diverges};
mod exec_config;
mod fixture;
use active::is_package_active;
mod supervise;
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use fixture::{apply_lifecycle, resolve_workflow_id, uninstall_catalog_package};
use serde_json::{Value, json};
use supervise::{next_backoff, next_backoff_divergence, next_backoff_diverges, next_step};

macro_rules! entry {
    ($function:literal, $kind:expr) => {
        AdapterEntry {
            module: "Services.PluginSystem",
            function: $function,
            kind: $kind,
        }
    };
}

macro_rules! hook {
    ($function:literal, $crate_name:literal, $item:literal, $why:literal) => {
        entry!(
            $function,
            AdapterKind::Exempt(Exemption::NeedsHook {
                crate_name: $crate_name,
                item: $item,
                why: $why,
            })
        )
    };
}

#[rustfmt::skip]
pub const ENTRIES: &[AdapterEntry] = &[
    hook!("matchesCatalogFilter", "noko", "src/commands/plugin.rs::PluginCommand::run", "src/commands/plugin.rs::PluginCommand::run filters retained_external_descriptors by substring and prints the selected IDs; it has no model catalog-state input. Exposing the modeled predicate requires extracting a state-aware decision from output handling."),
    hook!("searchCatalog", "noko", "src/commands/plugin.rs::PluginCommand::run", "src/commands/plugin.rs::PluginCommand::run selects static retained descriptors and prints IDs, rather than consuming the model catalog state. A matching operation requires separating selection from output and introducing the missing state input."),
    hook!("launchPluginCommand", "noko-plugin", "noko_plugin::launcher::PluginLauncher::run_cli_command", "noko_plugin::launcher::PluginLauncher::run_cli_command combines admission and pinned executable identity with process and sandbox effects; exposing the modeled launch decision requires extracting it from those effects."),
    hook!("launchEventStream", "noko-plugin", "noko_plugin::launcher::PluginLauncher::run_event_stream_for_digest", "noko_plugin::launcher::PluginLauncher::run_event_stream_for_digest combines admission and pinned executable identity with process and sandbox effects; exposing the modeled launch decision requires extracting it from those effects."),
    entry!("packageCommandMatches", AdapterKind::Relational { call: package_matches, relation: manifest_decision, why: "For a single valid command, a synthetic available package projects resolver selection onto the matching singleton or empty list." }),
    entry!("resolveExecTarget", AdapterKind::KnownDivergence { call: resolve_exec, relation: shadow_divergence, applies: shadow_diverges, finding: "P9-DIV-PS-003: an enabled installed registration shadows an available package of the same ID in its store; Lean counts both and reports ambiguity." }),
    hook!("canRunUnconfined", "noko", "src/commands/plugin/exec.rs::require_approval_for_installation", "src/commands/plugin/exec.rs::require_approval_for_installation reads registry records, verified installation files, filesystem digests and receipts. A pure modeled approval predicate requires separating those reads and validation from the decision."),
    hook!("planPluginExec", "noko", "src/commands/plugin/exec.rs::run", "src/commands/plugin/exec.rs::run combines option parsing, configuration, filesystem-backed stores, resolution, network acquisition and installation. A pure plan requires separating those effects from planning."),
    entry!(
        "uninstallCatalogPackage",
        AdapterKind::Relational {
            call: uninstall_catalog_package,
            relation: manifest_decision,
            why: "An admitted local fixture projects lifecycle uninstall results to catalog states and errors.",
        }
    ),
    hook!("downloadCatalogPackage", "noko", "src/commands/plugin/acquire.rs::download_scoped", "src/commands/plugin/acquire.rs::download_scoped combines store reads, network catalog access, signature checks and installation. A modeled decision requires separating those effects and their results from control flow."),
    entry!("isPackageActiveForExec", AdapterKind::Relational {
        call: is_package_active, relation: manifest_decision,
        why: "An admitted synthetic command projects resolution success or disabled for each package state; metadata unrelated to activation is ignored.",
    }),
    entry!(
        "applyLifecycle",
        AdapterKind::Relational {
            call: apply_lifecycle,
            relation: manifest_decision,
            why: "For enabled records and update operations, public lifecycle storage projects onto the model's unchanged record or linked-source rejection.",
        }
    ),
    entry!(
        "actionBindings",
        AdapterKind::Relational {
            call: action_bindings,
            relation: manifest_decision,
            why: "The package API returns all bindings with workflow lists; the adapter selects the requested workflow.",
        }
    ),
    hook!("enabledBindings", "noko-plugin", "noko_plugin::resolution::PluginResolver::{resolve_inner,find_candidate}", "noko_plugin::resolution::PluginResolver::{resolve_inner,find_candidate} iterates registry snapshots, calls admission and returns a single candidate or ambiguity; exposing the modeled binding list requires separating snapshot and admission from selection."),
    entry!(
        "resolveWorkflowId",
        AdapterKind::Relational {
            call: resolve_workflow_id,
            relation: manifest_decision,
            why: "Admitted temporary plugin stores project production resolution onto the model binding and error shapes. The shared domain excludes legacy riela-to-noko alias targets, built-ins, and exact noko/calendar-list and noko/event-* identifiers.",
        }
    ),
    entry!(
        "supportsCmd",
        AdapterKind::Relational {
            call: supports_cmd,
            relation: manifest_decision,
            why: "The public command admission result represents whether the validated manifest has commands.",
        }
    ),
    entry!(
        "manifestValid",
        AdapterKind::Relational {
            call: manifest_valid,
            relation: manifest_decision,
            why: "Public parse and host validation expose admission for action-free, command-free manifests with explicit supported platforms.",
        }
    ),
    hook!("validateManifest", "noko", "src/commands/plugin/acquire.rs::validate_manifest", "src/commands/plugin/acquire.rs::validate_manifest fixes platform and host version, while the model supplies both; exposing the binary-only wrapper needs an out-of-slice binary change, and the public manifest validate_for checks host compatibility after parsing."),
    entry!(
        "isDeniedCommand",
        AdapterKind::Relational {
            call: is_denied_command,
            relation: manifest_decision,
            why: "On declared value-taking flags and valid denial paths, invert the public command_allowed decision.",
        }
    ),
    entry!("effectiveExecConfig", AdapterKind::Direct { call: exec_config::effective_exec_config }),
    hook!("launchPlugin", "noko-plugin", "noko_plugin::launcher::PluginLauncher::{run_action,run_action_matching}", "noko_plugin::launcher::PluginLauncher::{run_action,run_action_matching} combines admission and pinned executable identity with process and sandbox effects; exposing the modeled launch decision requires extracting it from those effects."),
    entry!(
        "extractCanonicalSubcommands",
        AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "isDeniedCommand",
        })
    ),
    entry!(
        "isTokenPrefix",
        AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "isDeniedCommand",
        })
    ),
    entry!(
        "dispatchHttpBearer",
        AdapterKind::Relational {
            call: dispatch_http_bearer,
            relation: manifest_decision,
            why: "The model includes ordinary API-key authentication, while Rust dispatches only plugin credentials and continues ordinary authentication.",
        }
    ),
    entry!(
        "authorizeHostCall",
        AdapterKind::Relational {
            call: authorize_host_call,
            relation: manifest_decision,
            why: "Issued confined plugin invocations expose authorization decisions through an authenticated live principal; revoked and owner operations fail closed.",
        }
    ),
    hook!("overlapsReservedOwnerPath", "noko-sandbox", "policy::paths::overlaps", "policy::paths::overlaps consumes private AdmittedPath values containing logical and physical path spellings and inode identities. Exposing it requires a visibility bridge in the concurrently edited policy module; exposing a faithful adapter also requires constructing admitted paths without changing filesystem admission behavior."),
    entry!(
        "semVerGe",
        AdapterKind::Relational {
            call: semver_ge,
            relation: manifest_decision,
            why: "Host-version admission exposes comparison of release-only semantic versions.",
        }
    ),
    entry!(
        "isExcludedWorkflowId",
        AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "validWorkflowId",
        })
    ),
    entry!(
        "validPluginId",
        AdapterKind::Relational {
            call: valid_plugin_id,
            relation: manifest_decision,
            why: "The public package manifest validator exposes the predicate through an otherwise valid manifest; inputs are restricted to the shared ASCII domain.",
        }
    ),
    entry!(
        "validSlug",
        AdapterKind::Relational {
            call: valid_slug,
            relation: manifest_decision,
            why: "The public package manifest validator exposes the predicate through an otherwise valid manifest; inputs are restricted to the shared ASCII domain.",
        }
    ),
    entry!(
        "validWorkflowId",
        AdapterKind::Relational {
            call: valid_workflow_id,
            relation: manifest_decision,
            why: "The public package manifest validator exposes the predicate through an otherwise valid manifest; inputs are restricted to the shared ASCII domain.",
        }
    ),
    entry!(
        "validExecutable",
        AdapterKind::Relational {
            call: valid_executable,
            relation: manifest_decision,
            why: "The public package manifest validator exposes the predicate through an otherwise valid manifest; inputs are restricted to the shared ASCII domain.",
        }
    ),
    entry!(
        "isExcludedCommandName",
        AdapterKind::Relational {
            call: excluded_command_name,
            relation: manifest_decision,
            why: "On well-formed slugs, package manifest command validation rejects exactly reserved names.",
        }
    ),
    hook!("canonicalPath", "noko-sandbox", "noko_sandbox::policy::paths::clean_path", "noko_sandbox::policy::paths::clean_path normalizes slash and dot segments and rejects root, whereas the model checks an already canonical path and allows root. The helper is not equivalent; matching the model requires changing or extracting product semantics."),
    hook!("pathContains", "noko-sandbox", "policy::paths::overlaps", "policy::paths::overlaps returns symmetric overlap across logical and physical paths and inode identity; exposing the model's directional containment would require extracting a separate decision from that implementation."),
    entry!(
        "effectiveScopes",
        AdapterKind::Relational {
            call: effective_scopes,
            relation: manifest_decision,
            why: "The registry issues an invocation with set-valued scopes; the shared domain uses sorted unique scopes.",
        }
    ),
    entry!("nextBackoff", AdapterKind::KnownDivergence {
        call: next_backoff,
        relation: next_backoff_divergence,
        finding: "P9-DIV-PS-002: productive transient failure doubles the reset backoff to two rather than one; the production overflow guard was removed after saturating backoff was implemented (P9-O3-ADP-SP-A-R)",
        applies: next_backoff_diverges,
    }),
    entry!(
        "eventHookValid",
        AdapterKind::Relational {
            call: event_hook_valid,
            relation: manifest_decision,
            why: "Public manifest parse exposes event subscription, mode, timeout, and grant validation for valid entry names and executable.",
        }
    ),
    hook!("selectPublishPlan", "noko-pkg", "noko_pkg::publish::{publish_with_registry_mode,transport::{prepare,finish}}", "noko_pkg::publish::{publish_with_registry_mode,transport::{prepare,finish}} interleaves branch and destination checks with Git, filesystem preparation and publication. A pure plan requires separating those effects."),
    entry!("nextStep", AdapterKind::Relational {
        call: next_step, relation: manifest_decision,
        why: "The production supervisor step is projected to the model variants with whole-second delays and i32 exit codes.",
    }),
    entry!(
        "reservedEnvName",
        AdapterKind::Relational {
            call: reserved_env_name,
            relation: manifest_decision,
            why: "For well-formed uppercase environment names, the inverse public grant-allowlist decision is the reserved-name predicate.",
        }
    ),
];

fn fixture_tempdir() -> Result<tempfile::TempDir, AdapterError> {
    let parent = std::path::Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../target"));
    std::fs::create_dir_all(parent).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let parent = std::fs::canonicalize(parent).map_err(|e| AdapterError::Rust(e.to_string()))?;
    tempfile::TempDir::new_in(parent).map_err(|e| AdapterError::Rust(e.to_string()))
}
fn manifest_decision(_args: &Value, rust: &Value, oracle: &Value) -> bool {
    rust == oracle
}
fn manifest_validation(args: &Value, field: &str, key: &str) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &[key]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let input = args
        .get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode(key.into()))?;
    let mut manifest = json!({"id":"example", "name":"Example", "version":"1.0.0", "actions":[{"name":"run", "executable":"bin/run", "workflow_ids":["noko/run"]}]});
    match field {
        "id" => manifest["id"] = json!(input),
        "name" => manifest["actions"][0]["name"] = json!(input),
        "executable" => manifest["actions"][0]["executable"] = json!(input),
        "workflow" => manifest["actions"][0]["workflow_ids"] = json!([input]),
        _ => return Err(AdapterError::Domain("unknown predicate".into())),
    }
    let decoded: noko_pkg::plugin_manifest::PluginManifest =
        serde_json::from_value(manifest).map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(json!(decoded.validate().is_ok()))
}
fn valid_plugin_id(args: &Value) -> Result<Value, AdapterError> {
    manifest_validation(args, "id", "id")
}
fn valid_slug(args: &Value) -> Result<Value, AdapterError> {
    manifest_validation(args, "name", "s")
}
fn valid_executable(args: &Value) -> Result<Value, AdapterError> {
    manifest_validation(args, "executable", "s")
}
fn valid_workflow_id(args: &Value) -> Result<Value, AdapterError> {
    manifest_validation(args, "workflow", "s")
}
fn string_list(args: &Value, key: &str) -> Result<Vec<String>, AdapterError> {
    serde_json::from_value(
        args.get(key)
            .cloned()
            .ok_or_else(|| AdapterError::Decode(key.into()))?,
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn issue(
    declared: &[String],
    ceiling: &[String],
) -> Result<
    (
        noko_plugin::invocation::PluginInvocationRegistry,
        noko_plugin::invocation::InvocationLease,
        std::time::Instant,
    ),
    AdapterError,
> {
    use noko_plugin::invocation::{
        InvocationEntry, InvocationRegistration, ManifestEntry, PluginInvocationRegistry, ScopeSet,
    };
    let toml = format!(
        "id = 'example'\nname = 'Example'\nversion = '1.0.0'\n[[actions]]\nname = 'run'\nexecutable = 'run'\nhost_scopes = {}\n",
        json!(declared)
    );
    let manifest = noko_plugin::manifest::PluginManifest::parse(&toml)
        .map_err(|e| AdapterError::Domain(e.to_string()))?;
    let entry = InvocationEntry::for_manifest(&manifest, ManifestEntry::Action("run"))
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let now = std::time::Instant::now();
    let registry = PluginInvocationRegistry::new();
    let lease = registry
        .issue(
            InvocationRegistration {
                entry,
                workflow_session_id: None,
                caller_ceiling: ScopeSet::new(ceiling.to_vec())
                    .map_err(|e| AdapterError::Domain(e.to_string()))?,
                confinement_established: true,
                expires_at: now + std::time::Duration::from_secs(60),
            },
            now,
        )
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok((registry, lease, now))
}
fn effective_scopes(args: &Value) -> Result<Value, AdapterError> {
    let declared = string_list(args, "declared")?;
    let ceiling = string_list(args, "ceiling")?;
    let (registry, lease, now) = issue(&declared, &ceiling)?;
    let principal = registry.dispatch_http_bearer(Some(lease.token().expose_secret()), now);
    let noko_plugin::auth::HttpBearerDispatch::Plugin(principal) = principal else {
        return Err(AdapterError::Rust("issued token rejected".into()));
    };
    let context = principal
        .context(now)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(context.effective_scopes().iter().collect::<Vec<_>>()))
}
fn dispatch_http_bearer(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin::auth::HttpBearerDispatch;
    let (registry, lease, now) = issue(&[], &[])?;
    let token = args
        .get("token")
        .ok_or_else(|| AdapterError::Decode("token".into()))?;
    let kind = token
        .get("kind")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("kind".into()))?;
    let digest = token
        .pointer("/fields/digest")
        .and_then(Value::as_str)
        .unwrap_or("");
    let entries = args
        .get("registry")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("registry".into()))?;
    let matched = entries
        .iter()
        .find(|e| e.get("digest").and_then(Value::as_str) == Some(digest));
    let active = matched
        .and_then(|e| e.pointer("/ctx/active"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let invalid = format!(
        "{}{}",
        noko_plugin::invocation::PLUGIN_BEARER_PREFIX,
        digest
    );
    let bearer = match kind {
        "missing" => None,
        "pluginToken" if active => Some(lease.token().expose_secret()),
        "pluginToken" => Some(invalid.as_str()),
        "clientKey" => Some(digest),
        _ => return Err(AdapterError::Decode("kind".into())),
    };
    let dispatch = registry.dispatch_http_bearer(bearer, now);
    let result = match dispatch {
        HttpBearerDispatch::Plugin(principal) => {
            let context = principal
                .context(now)
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            if matched
                .and_then(|e| e.pointer("/ctx/pluginId"))
                .and_then(Value::as_str)
                != Some(context.plugin_id().as_str())
            {
                return Err(AdapterError::Domain(
                    "plugin identity outside fixture domain".into(),
                ));
            }
            json!({"kind":"plugin", "fields":{"ctx":matched.and_then(|e| e.get("ctx"))}})
        }
        HttpBearerDispatch::Unauthorized => json!({"kind":"denied401", "fields":{}}),
        HttpBearerDispatch::ContinueOrdinary => {
            let keys = string_list(args, "clientKeys")?;
            json!({"kind":if kind == "clientKey" && keys.iter().any(|k| k == digest) {"clientKey"} else {"denied401"}, "fields":{}})
        }
    };
    Ok(result)
}
fn action_bindings(args: &Value) -> Result<Value, AdapterError> {
    let record = args
        .get("r")
        .ok_or_else(|| AdapterError::Decode("r".into()))?;
    let wf = args
        .get("wf")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("wf".into()))?;
    let id = record
        .get("id")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("id".into()))?;
    let actions = record
        .pointer("/manifest/actions")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("actions".into()))?;
    let converted: Vec<Value> = actions.iter().map(|a| json!({"name":a["name"], "executable":a["pinnedExecutable"], "workflow_ids":a["workflowIds"], "host_scopes":a["declaredHostScopes"]})).collect();
    let manifest: noko_pkg::plugin_manifest::PluginManifest = serde_json::from_value(
        json!({"id":id,"name":"Example","version":"1.0.0","actions":converted}),
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let bindings = manifest
        .action_bindings()
        .map_err(|e| AdapterError::Domain(e.into()))?;
    Ok(json!(bindings.into_iter().filter(|b| b.workflow_ids.iter().any(|w| w == wf)).map(|b| json!({"pluginId":b.plugin_id,"action":b.action_name,"executable":b.pinned_executable,"scopes":b.host_scopes})).collect::<Vec<_>>()))
}
fn supports_cmd(args: &Value) -> Result<Value, AdapterError> {
    let commands = args
        .pointer("/m/commands")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("commands".into()))?;
    let mut toml = "id = 'example'\nname = 'Example'\nversion = '1.0.0'\n".to_owned();
    for (index, _) in commands.iter().enumerate() {
        toml.push_str(&format!(
            "[[commands]]\nname = 'cmd-{index}'\nexecutable = 'run'\n"
        ));
    }
    let manifest = noko_plugin::manifest::PluginManifest::parse(&toml)
        .map_err(|e| AdapterError::Domain(e.to_string()))?;
    Ok(json!(
        noko_plugin::resolution::require_command_support(&manifest).is_ok()
    ))
}
fn is_denied_command(args: &Value) -> Result<Value, AdapterError> {
    let name = args
        .get("cmdName")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("cmdName".into()))?;
    let flags = string_list(args, "valueFlags")?;
    let argv = string_list(args, "finalChildArgv")?;
    let rules: Vec<Vec<String>> = serde_json::from_value(
        args.pointer("/cfg/deniedCommands")
            .cloned()
            .ok_or_else(|| AdapterError::Decode("deniedCommands".into()))?,
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let mut toml = format!(
        "id = 'example'\nname = 'Example'\nversion = '1.0.0'\n[[commands]]\nname = {}\nexecutable = 'run'\n",
        json!(name)
    );
    for flag in flags {
        let flag = flag
            .strip_prefix("--")
            .ok_or_else(|| AdapterError::Domain("flag".into()))?;
        toml.push_str(&format!(
            "[[commands.flags]]\nname = {}\ntakes_value = true\n",
            json!(flag)
        ));
    }
    let manifest = noko_plugin::manifest::PluginManifest::parse(&toml)
        .map_err(|e| AdapterError::Domain(e.to_string()))?;
    let command = manifest
        .commands()
        .first()
        .ok_or_else(|| AdapterError::Rust("missing command".into()))?;
    let denials: Vec<String> = rules.iter().map(|r| r.join(" ")).collect();
    Ok(json!(!noko_plugin::manifest::command_allowed(
        command, &argv, &denials
    )))
}
fn semver_ge(args: &Value) -> Result<Value, AdapterError> {
    let version = |key: &str| -> Result<String, AdapterError> {
        let obj = args
            .get(key)
            .ok_or_else(|| AdapterError::Decode(key.into()))?;
        let component = |name: &str| -> Result<u64, AdapterError> {
            crate::canon::decode_u64(
                obj.get(name)
                    .ok_or_else(|| AdapterError::Decode(name.into()))?,
            )
            .map_err(|e| AdapterError::Decode(e.to_string()))
        };
        Ok(format!(
            "{}.{}.{}",
            component("major")?,
            component("minor")?,
            component("patch")?
        ))
    };
    let current = version("a")?;
    let minimum = version("b")?;
    let toml = format!(
        "id = 'example'\nname = 'Example'\nversion = '1.0.0'\nmin_noko_version = {}\n",
        json!(minimum)
    );
    let manifest = noko_plugin::manifest::PluginManifest::parse(&toml)
        .map_err(|e| AdapterError::Domain(e.to_string()))?;
    let host = current
        .parse()
        .map_err(|e: _| AdapterError::Domain(format!("{e}")))?;
    Ok(json!(
        manifest
            .validate_for(noko_plugin::manifest::Platform::LinuxX64, &host)
            .is_ok()
    ))
}
pub(super) fn authorize_host_call(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin::auth::{HttpBearerDispatch, PluginHostOperation};
    let ctx = args
        .get("ctx")
        .ok_or_else(|| AdapterError::Decode("ctx".into()))?;
    let scopes = string_list(ctx, "effectiveScopes")?;
    let active = ctx
        .get("active")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("active".into()))?;
    let confined = ctx
        .get("confinementEstablished")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("confinementEstablished".into()))?;
    if !confined {
        return Err(AdapterError::Domain(
            "unconfined contexts cannot be issued".into(),
        ));
    }
    let plugin_id = ctx
        .get("pluginId")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("pluginId".into()))?;
    if plugin_id != "example" {
        return Err(AdapterError::Domain(
            "issued fixture plugin is example".into(),
        ));
    }
    let (registry, lease, now) = issue(&scopes, &scopes)?;
    let HttpBearerDispatch::Plugin(principal) =
        registry.dispatch_http_bearer(Some(lease.token().expose_secret()), now)
    else {
        return Err(AdapterError::Rust("issued token rejected".into()));
    };
    if !active {
        registry.revoke(lease.invocation_id());
    }
    let op = args
        .get("op")
        .ok_or_else(|| AdapterError::Decode("op".into()))?;
    let kind = op
        .get("kind")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("kind".into()))?;
    let result = match kind {
        "ownerControl" => principal
            .authorize(PluginHostOperation::OwnerControl, now)
            .is_ok(),
        "scoped" => {
            let scope = op
                .pointer("/fields/reqScope")
                .and_then(Value::as_str)
                .ok_or_else(|| AdapterError::Decode("reqScope".into()))?;
            let target = op
                .pointer("/fields/targetPlugin")
                .ok_or_else(|| AdapterError::Decode("targetPlugin".into()))?;
            let target = if target.is_null() {
                None
            } else {
                Some(
                    noko_plugin::manifest::PluginId::parse(
                        target
                            .as_str()
                            .ok_or_else(|| AdapterError::Decode("targetPlugin".into()))?,
                    )
                    .map_err(|e| AdapterError::Domain(e.to_string()))?,
                )
            };
            principal
                .authorize(
                    PluginHostOperation::Scoped {
                        required_scope: scope,
                        target_plugin: target.as_ref(),
                    },
                    now,
                )
                .is_ok()
        }
        _ => return Err(AdapterError::Decode("op".into())),
    };
    Ok(json!(result))
}
fn excluded_command_name(args: &Value) -> Result<Value, AdapterError> {
    let name = args
        .get("s")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("s".into()))?;
    let value = json!({"id":"example","name":"Example","version":"1.0.0","commands":[{"name":name,"executable":"run"}]});
    let manifest: noko_pkg::plugin_manifest::PluginManifest =
        serde_json::from_value(value).map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(json!(manifest.validate().is_err()))
}
fn manifest_valid(args: &Value) -> Result<Value, AdapterError> {
    let m = args
        .get("m")
        .ok_or_else(|| AdapterError::Decode("m".into()))?;
    for field in ["actions", "commands"] {
        if !m
            .get(field)
            .and_then(Value::as_array)
            .ok_or_else(|| AdapterError::Decode(field.into()))?
            .is_empty()
        {
            return Err(AdapterError::Domain(
                "entries outside fixture domain".into(),
            ));
        }
    }
    let id = m
        .get("id")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("id".into()))?;
    let parse_version = |v: &Value| -> Result<String, AdapterError> {
        let number = |key| {
            crate::canon::decode_u64(
                v.get(key)
                    .ok_or_else(|| AdapterError::Decode(String::from(key)))?,
            )
            .map_err(|e| AdapterError::Decode(e.to_string()))
        };
        Ok(format!(
            "{}.{}.{}",
            number("major")?,
            number("minor")?,
            number("patch")?
        ))
    };
    let min = parse_version(
        m.get("minNokoVersion")
            .ok_or_else(|| AdapterError::Decode("minNokoVersion".into()))?,
    )?;
    let host = parse_version(
        args.get("version")
            .ok_or_else(|| AdapterError::Decode("version".into()))?,
    )?;
    let platform =
        |v: &Value| -> Result<(&'static str, noko_plugin::manifest::Platform), AdapterError> {
            match v.get("kind").and_then(Value::as_str) {
                Some("linuxX64") => Ok(("linux-x64", noko_plugin::manifest::Platform::LinuxX64)),
                Some("linuxArm64") => {
                    Ok(("linux-arm64", noko_plugin::manifest::Platform::LinuxArm64))
                }
                Some("darwinX64") => Ok(("darwin-x64", noko_plugin::manifest::Platform::DarwinX64)),
                Some("darwinArm64") => {
                    Ok(("darwin-arm64", noko_plugin::manifest::Platform::DarwinArm64))
                }
                _ => Err(AdapterError::Decode("platform".into())),
            }
        };
    let platforms = m
        .get("platforms")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("platforms".into()))?;
    if platforms.is_empty() {
        return Err(AdapterError::Domain(
            "empty platform list is rejected during parse".into(),
        ));
    }
    let supported = platforms
        .iter()
        .map(|p| platform(p).map(|(name, _)| name))
        .collect::<Result<Vec<_>, _>>()?;
    if m.pointer("/sandbox/kind").and_then(Value::as_str) != Some("mode") {
        return Err(AdapterError::Domain("unsupported sandbox variant".into()));
    }
    let toml = format!(
        "id = {}\nname = 'Example'\nversion = '1.0.0'\nmin_noko_version = {}\nplatforms = {}\n",
        json!(id),
        json!(min),
        json!(supported)
    );
    let Ok(manifest) = noko_plugin::manifest::PluginManifest::parse(&toml) else {
        return Ok(json!(false));
    };
    let host = host
        .parse()
        .map_err(|e: _| AdapterError::Domain(format!("{e}")))?;
    let (_, target) = platform(
        args.get("platform")
            .ok_or_else(|| AdapterError::Decode("platform".into()))?,
    )?;
    Ok(json!(manifest.validate_for(target, &host).is_ok()))
}
fn event_hook_valid(args: &Value) -> Result<Value, AdapterError> {
    let hook = args
        .get("h")
        .ok_or_else(|| AdapterError::Decode("h".into()))?;
    let name = hook
        .get("name")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("name".into()))?;
    let on = string_list(hook, "on")?;
    let env = string_list(hook, "envGrant")?;
    let scopes = string_list(hook, "declaredHostScopes")?;
    let mode = hook
        .pointer("/mode/kind")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("mode".into()))?;
    let network = hook
        .pointer("/network/kind")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("network".into()))?;
    let timeout = crate::canon::decode_u64(
        hook.get("timeoutSeconds")
            .ok_or_else(|| AdapterError::Decode("timeoutSeconds".into()))?,
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let toml = format!(
        "id='example'\nname='Example'\nversion='1.0.0'\n[[events]]\nname={}\nexecutable='run'\non={}\nmode={}\nnetwork={}\nenv={}\nhost_scopes={}\ntimeout_seconds={}\n",
        json!(name),
        json!(on),
        json!(mode),
        json!(network),
        json!(env),
        json!(scopes),
        timeout
    );
    Ok(json!(
        noko_plugin::manifest::PluginManifest::parse(&toml).is_ok()
    ))
}
fn reserved_env_name(args: &Value) -> Result<Value, AdapterError> {
    let name = args
        .get("n")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("n".into()))?;
    let valid_shape = !name.is_empty()
        && name.len() <= 64
        && name.as_bytes()[0].is_ascii_uppercase()
        && name
            .bytes()
            .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_');
    if !valid_shape {
        return Err(AdapterError::Domain(
            "environment name outside the shared syntax domain".into(),
        ));
    }
    Ok(json!(!noko_sandbox::granted_environment_name_allowed(name)))
}
