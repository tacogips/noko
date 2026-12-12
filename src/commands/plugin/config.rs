//! Owner-managed execution policy. Unsupported release approval fails closed.
use std::path::Path;

use noko_flock::{LockFile, LockMode};
use noko_fsafe::{OwnerCheck, PrivateDirOptions, ensure_private_dir, read_private, write_private};
use noko_plugin::exec_config::{effective, valid_rule};
use toml::{Value, map::Map};

use crate::composition::Composition;

pub(super) fn valid_args(args: &[String]) -> bool {
    match args.first().map(String::as_str) {
        Some("show") => args.len() == 1,
        Some("deny" | "allow") => args.len() == 2,
        Some("set-auto-install") => args.len() == 2 && matches!(args[1].as_str(), "on" | "off"),
        Some("set-sandbox") => {
            matches!(args.len(), 2 | 4)
                && matches!(args[1].as_str(), "true" | "false")
                && !(args.len() == 2 && args[1] == "true")
                && (args.len() == 2 || (args[2] == "--release" && !args[3].starts_with('-')))
        }
        Some("set-egress") => {
            args.len() >= 4
                && args[1] == "--release"
                && (args[3..] == ["--clear"]
                    || (args.len() >= 5
                        && (args.len() - 3).is_multiple_of(2)
                        && args[3..].as_chunks::<2>().0.iter().all(|pair| {
                            pair[0] == "--allow-host"
                                && !pair[1].is_empty()
                                && !pair[1].starts_with('-')
                        })))
        }
        _ => false,
    }
}

pub(super) fn run(
    ctx: &Composition,
    project: bool,
    working_dir: &Path,
    args: &[String],
) -> Result<(), String> {
    let path = if project {
        working_dir.join(".noko/config.toml")
    } else {
        ctx.config_location().path.clone()
    };
    let op = args[0].as_str();
    if project
        && (op == "allow"
            || (op == "set-auto-install" && args[1] == "on")
            || matches!(op, "set-sandbox" | "set-egress"))
    {
        return Err("project configuration cannot relax execution policy".into());
    }
    if op == "set-sandbox" && args.len() == 2 && args[1] == "false" {
        return Err("sandbox opt-out requires an approved immutable release".into());
    }
    let release_scoped = op == "set-egress" || (op == "set-sandbox" && args.len() == 4);
    if release_scoped && !valid_release_id(&args[2 + usize::from(op == "set-sandbox")]) {
        return Err("invalid release ID".into());
    }
    // Keep the verified installation stable until its receipt is persisted.
    let _transaction = if release_scoped {
        Some(super::acquire::transaction_lock(
            &ctx.home.join(".noko/plugins"),
        )?)
    } else {
        None
    };
    let approval = if (op == "set-sandbox" && args[1] == "false")
        || (op == "set-egress" && args[3] != "--clear")
    {
        let release = if op == "set-sandbox" {
            &args[3]
        } else {
            &args[2]
        };
        Some(
            approval_for_install(ctx, working_dir, release, op, args).map_err(|error| {
                if error == "approval requires a verified installed release" {
                    if op == "set-sandbox" {
                        "sandbox opt-out requires an approved immutable release".to_owned()
                    } else {
                        "egress approval requires an approved immutable release".to_owned()
                    }
                } else {
                    error
                }
            })?,
        )
    } else {
        None
    };
    if release_scoped {
        let (kind, release) = if op == "set-sandbox" {
            (noko_plugin::approval::ApprovalKind::Unsandboxed, &args[3])
        } else {
            (noko_plugin::approval::ApprovalKind::Egress, &args[2])
        };
        return noko_plugin::approval::write_receipt(&path, &kind, release, approval);
    }
    if op == "show" {
        let user = read(&ctx.config_location().path)?;
        let local = read(&working_dir.join(".noko/config.toml"))?;
        println!("{}", render(&effective(user, &local)?)?);
        return Ok(());
    }
    if matches!(op, "deny" | "allow") && !valid_rule(&args[1]) {
        return Err("invalid denied command rule".into());
    }
    let parent = path.parent().ok_or("invalid configuration path")?;
    ensure_private_dir(parent, &PrivateDirOptions::default()).map_err(|e| e.to_string())?;
    let lock = LockFile::open(&parent.join(".plugin-config.lock")).map_err(|e| e.to_string())?;
    lock.lock(LockMode::Exclusive).map_err(|e| e.to_string())?;
    let mut root = read(&path)?;
    let exec = table(table(&mut root, "plugin")?, "exec")?;
    match op {
        "deny" | "allow" => {
            let rules = exec
                .entry("denied_commands")
                .or_insert_with(|| Value::Array(Vec::new()))
                .as_array_mut()
                .ok_or("invalid denied_commands")?;
            if rules
                .iter()
                .any(|v| !v.is_str() || !valid_rule(v.as_str().unwrap_or("")))
            {
                return Err("invalid denied_commands".into());
            }
            if op == "deny" && !rules.iter().any(|v| v.as_str() == Some(&args[1])) {
                rules.push(Value::String(args[1].clone()));
            }
            if op == "allow" {
                rules.retain(|v| v.as_str() != Some(&args[1]));
            }
        }
        "set-auto-install" => {
            exec.insert("auto_install".into(), Value::Boolean(args[1] == "on"));
        }
        _ => return Err("invalid plugin config operation".into()),
    }
    write_private(&path, render(&root)?.as_bytes()).map_err(|e| e.to_string())
}

fn release_id_text(release: &noko_plugin::approval::ReleaseId) -> String {
    format!(
        "{}@{}+sha256:{}",
        release.plugin, release.version, release.artifact_sha256
    )
}

fn approval_for_install(
    ctx: &Composition,
    work: &Path,
    release: &str,
    op: &str,
    args: &[String],
) -> Result<noko_plugin::approval::ApprovalReceipt, String> {
    use noko_plugin::{
        approval::{self, ApprovalKind, ApprovalReceipt},
        manifest::PluginId,
        registry::{PluginSource, PluginStore},
    };
    let plugin_text = release.split_once('@').ok_or("invalid release ID")?.0;
    let plugin = PluginId::parse(plugin_text).map_err(|e| e.to_string())?;
    let local_root = work.join(".noko/plugins");
    if !same_home(work, &ctx.home)
        && super::store_exists(&local_root)
        && PluginStore::open(&local_root)
            .map_err(|e| e.to_string())?
            .read()
            .map_err(|e| e.to_string())?
            .get(&plugin)
            .is_some()
    {
        return Err("project plugin cannot receive execution approval".into());
    }
    let root = ctx.home.join(".noko/plugins");
    let store = PluginStore::open(&root)
        .map_err(|_| "approval requires a verified installed release".to_owned())?;
    let snapshot = store.read().map_err(|e| e.to_string())?;
    let record = snapshot
        .get(&plugin)
        .ok_or("approval requires a verified installed release")?;
    if record.source_kind() != PluginSource::Installed {
        return Err("approval requires a verified installed release".into());
    }
    let path = root
        .join("verified-releases")
        .join(format!("{}.json", plugin.as_str()));
    let verified = approval::read_verified_installation(&path)
        .map_err(|_| "approval requires a verified installed release".to_owned())?;
    if verified.record != *record
        || release_id_text(&verified.release_id) != release
        || verified.signature_sha256.len() != 64
        || !verified
            .signature_sha256
            .bytes()
            .all(|b| b.is_ascii_hexdigit())
    {
        return Err("approval requires a verified installed release".into());
    }
    let digest = approval::installed_dir_digest(record.root_path())?;
    if digest != verified.installed_dir_digest
        || store.read().map_err(|e| e.to_string())?.get(&plugin) != Some(record)
    {
        return Err("installed release changed since verification".into());
    }
    let (kind, egress_hosts) = if op == "set-sandbox" {
        (ApprovalKind::Unsandboxed, Vec::new())
    } else {
        (
            ApprovalKind::Egress,
            args[3..]
                .as_chunks::<2>()
                .0
                .iter()
                .map(|pair| pair[1].clone())
                .collect(),
        )
    };
    Ok(ApprovalReceipt {
        release_id: verified.release_id,
        installed_dir_digest: digest,
        approved_at: chrono::Utc::now(),
        kind,
        egress_hosts,
    })
}

fn valid_release_id(value: &str) -> bool {
    let Some((identity, digest)) = value.rsplit_once("+sha256:") else {
        return false;
    };
    let Some((plugin, version)) = identity.split_once('@') else {
        return false;
    };
    noko_plugin::manifest::PluginId::parse(plugin).is_ok()
        && semver::Version::parse(version).is_ok()
        && digest.len() == 64
        && digest.bytes().all(|byte| byte.is_ascii_hexdigit())
}

pub(super) fn denials(ctx: &Composition, working_dir: &Path) -> Result<Vec<String>, String> {
    let user = read(&ctx.config_location().path)?;
    let local = read(&working_dir.join(".noko/config.toml"))?;
    let merged = effective(user, &local)?;
    let value = merged
        .get("plugin")
        .and_then(Value::as_table)
        .and_then(|p| p.get("exec"))
        .and_then(Value::as_table)
        .and_then(|e| e.get("denied_commands"));
    value.map_or(Ok(Vec::new()), |v| {
        v.as_array()
            .ok_or("invalid denied_commands".to_owned())?
            .iter()
            .map(|v| {
                v.as_str()
                    .filter(|s| valid_rule(s))
                    .map(str::to_owned)
                    .ok_or("invalid denied_commands".to_owned())
            })
            .collect()
    })
}

fn table<'a>(
    parent: &'a mut Map<String, Value>,
    name: &str,
) -> Result<&'a mut Map<String, Value>, String> {
    parent
        .entry(name)
        .or_insert_with(|| Value::Table(Map::new()))
        .as_table_mut()
        .ok_or_else(|| format!("invalid {name} configuration"))
}

fn read(path: &Path) -> Result<Map<String, Value>, String> {
    match std::fs::symlink_metadata(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Map::new()),
        Err(e) => return Err(e.to_string()),
        Ok(_) => {}
    }
    let check = OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: Some(0o600),
    };
    let bytes = read_private(path, 1024 * 1024, &check).map_err(|e| e.to_string())?;
    let text = std::str::from_utf8(&bytes).map_err(|e| e.to_string())?;
    text.parse::<Value>()
        .map_err(|e| e.to_string())?
        .as_table()
        .cloned()
        .ok_or_else(|| "invalid configuration".into())
}

fn render(root: &Map<String, Value>) -> Result<String, String> {
    toml::to_string(&Value::Table(root.clone())).map_err(|e| e.to_string())
}

pub(super) struct CatalogConfig {
    pub registry_id: String,
    pub url: String,
    pub keys: Vec<noko_pkg::plugin_release::PublisherKey>,
}

pub(super) fn catalog_trust(
    ctx: &Composition,
    work: &Path,
) -> Result<Option<CatalogConfig>, super::exec::CliError> {
    let local = if same_home(work, &ctx.home) {
        Map::new()
    } else {
        read(&work.join(".noko/config.toml"))?
    };
    if local
        .get("plugin")
        .and_then(Value::as_table)
        .is_some_and(|p| p.contains_key("catalog"))
    {
        return Err("plugin catalog enrollment is user-only".into());
    }
    let user = read(&ctx.config_location().path)?;
    let Some(value) = user
        .get("plugin")
        .and_then(Value::as_table)
        .and_then(|p| p.get("catalog"))
    else {
        return Ok(None);
    };
    let table = value.as_table().ok_or("invalid plugin catalog")?;
    let registry_id = table
        .get("registry_id")
        .and_then(Value::as_str)
        .ok_or("invalid catalog registry_id")?
        .to_owned();
    let url = ctx
        .runtime_config()
        .map_err(|e| e.to_string())?
        .plugin_catalog
        .url
        .clone()
        .or_else(|| table.get("url").and_then(Value::as_str).map(str::to_owned))
        .ok_or("invalid catalog url")?;
    let keys = table
        .get("keys")
        .and_then(Value::as_array)
        .ok_or("invalid catalog keys")?
        .iter()
        .map(|key| {
            noko_pkg::plugin_release::PublisherKey::parse(
                key.as_str().ok_or("invalid catalog key")?,
            )
            .map_err(|e| e.to_string())
        })
        .collect::<Result<Vec<_>, _>>()?;
    if keys.is_empty() && registry_id != noko_pkg::trust_root::OFFICIAL_REGISTRY_ID {
        return Err("catalog requires publisher keys".into());
    }
    Ok(Some(CatalogConfig {
        registry_id,
        url,
        keys,
    }))
}

pub(super) fn auto_install(
    ctx: &Composition,
    work: &Path,
    offline: bool,
) -> Result<bool, super::exec::CliError> {
    if offline {
        return Ok(false);
    }
    let user = read(&ctx.config_location().path)?;
    let local = read(&work.join(".noko/config.toml"))?;
    let merged = effective(user, &local)?;
    Ok(merged
        .get("plugin")
        .and_then(Value::as_table)
        .and_then(|p| p.get("exec"))
        .and_then(Value::as_table)
        .and_then(|e| e.get("auto_install"))
        .and_then(Value::as_bool)
        .unwrap_or(true))
}

fn same_home(work: &Path, home: &Path) -> bool {
    matches!((work.canonicalize(), home.canonicalize()), (Ok(work), Ok(home)) if work == home)
}

pub(super) fn resolve_trust(
    config: CatalogConfig,
    min_serial: u64,
) -> noko_pkg::plugin_release::CatalogTrust {
    if config.registry_id == noko_pkg::trust_root::OFFICIAL_REGISTRY_ID {
        let mut trust = noko_pkg::trust_root::official_trust();
        trust.min_serial = trust.min_serial.max(min_serial);
        trust
    } else {
        noko_pkg::plugin_release::CatalogTrust {
            registry_id: config.registry_id,
            keys: config.keys,
            min_serial,
        }
    }
}

#[cfg(test)]
mod final_review_tests {
    use super::*;

    #[test]
    fn official_catalog_uses_embedded_trust_instead_of_configured_keys() {
        let configured = noko_pkg::plugin_release::PublisherKey::parse(
            "ed25519:0000000000000000000000000000000000000000000000000000000000000000",
        )
        .unwrap();
        let embedded = noko_pkg::trust_root::official_trust();
        assert!(
            !embedded
                .keys
                .iter()
                .any(|key| key.key_id() == configured.key_id())
        );
        let trust = resolve_trust(
            CatalogConfig {
                registry_id: noko_pkg::trust_root::OFFICIAL_REGISTRY_ID.into(),
                url: "https://example.invalid".into(),
                keys: vec![configured],
            },
            8,
        );
        assert_eq!(trust.registry_id, embedded.registry_id);
        assert_eq!(
            trust
                .keys
                .iter()
                .map(|key| key.key_id())
                .collect::<Vec<_>>(),
            embedded
                .keys
                .iter()
                .map(|key| key.key_id())
                .collect::<Vec<_>>()
        );
        assert_eq!(trust.min_serial, embedded.min_serial.max(8));
    }

    #[test]
    fn custom_catalog_preserves_configured_keys() {
        let configured = noko_pkg::plugin_release::PublisherKey::parse(
            "ed25519:0000000000000000000000000000000000000000000000000000000000000000",
        )
        .unwrap();
        let key_id = configured.key_id().to_owned();
        let trust = resolve_trust(
            CatalogConfig {
                registry_id: "custom".into(),
                url: "https://example.invalid".into(),
                keys: vec![configured],
            },
            8,
        );
        assert_eq!(trust.registry_id, "custom");
        assert_eq!(trust.keys.len(), 1);
        assert_eq!(trust.keys[0].key_id(), key_id);
        assert_eq!(trust.min_serial, 8);
    }

    #[test]
    fn catalog_trust_reads_config_location_and_ignores_env_url() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let xdg = root.join("xdg");
        let work = root.join("work");
        std::fs::create_dir_all(&work).unwrap();
        let config_path = xdg.join("noko/config.toml");
        ensure_private_dir(config_path.parent().unwrap(), &PrivateDirOptions::default()).unwrap();
        let key = "ed25519:0000000000000000000000000000000000000000000000000000000000000000";
        let toml = format!(
            "[plugin.catalog]\nregistry_id = \"custom\"\nurl = \"https://plugins.example.test/catalog.json\"\nkeys = [\"{key}\"]\n"
        );
        write_private(&config_path, toml.as_bytes()).unwrap();

        let mut env = noko_sandbox::EnvMap::new();
        env.insert("XDG_CONFIG_HOME".into(), xdg.display().to_string());
        env.insert(
            "NOKO_PLUGIN_REGISTRY_URL".into(),
            "https://ignored-env.example.test/catalog.json".into(),
        );
        let ctx = Composition::from_parts(
            Default::default(),
            env,
            root.clone(),
            work.clone(),
            root.join("app"),
            root.join("noko"),
        );

        let catalog = catalog_trust(&ctx, &work).unwrap().unwrap();
        assert_eq!(catalog.registry_id, "custom");
        assert_eq!(catalog.url, "https://plugins.example.test/catalog.json");
        assert_eq!(catalog.keys.len(), 1);
    }
}
