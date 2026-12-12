//! Owner-controlled inbound persona-router grant configuration.
use std::{collections::BTreeSet, path::Path};

use noko_server::builtin_execution::PersonaRouterAuthority;
use serde::Deserialize;

#[derive(Clone, Debug, Deserialize)]
struct Entry {
    binding: String,
    workflow: String,
    caller: String,
    tenant: String,
    scope: String,
    personas: Vec<String>,
}

fn identifier(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
}

/// Validated operator grants, loaded once when the dispatcher is constructed.
#[derive(Default)]
pub(crate) struct Grants(Vec<Entry>);

impl Grants {
    pub(crate) fn select(
        &self,
        binding: &str,
        workflow: &str,
        owner: &str,
    ) -> Option<PersonaRouterAuthority> {
        self.0
            .iter()
            .find(|entry| {
                entry.binding == binding && entry.workflow == workflow && entry.caller == owner
            })
            .map(|entry| PersonaRouterAuthority {
                caller: entry.caller.clone(),
                tenant: entry.tenant.clone(),
                scope: entry.scope.clone(),
                personas: entry.personas.iter().cloned().collect(),
            })
    }
}

/// Load only the private user configuration. The catalog must come from a trusted provider.
#[cfg(test)]
pub(crate) fn load(home: &Path, catalog: &BTreeSet<String>) -> Result<Grants, &'static str> {
    load_at(&home.join(".config/noko/config.toml"), catalog)
}

pub(crate) fn load_at(
    config_path: &Path,
    catalog: &BTreeSet<String>,
) -> Result<Grants, &'static str> {
    const ERROR: &str = "INVALID_CONFIG: invalid persona-router grants";
    let check = noko_fsafe::OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: Some(0o600),
    };
    let bytes = match noko_fsafe::read_private(config_path, 1024 * 1024, &check) {
        Ok(bytes) => bytes,
        Err(noko_fsafe::FsafeError::Io { source, .. })
            if source.kind() == std::io::ErrorKind::NotFound =>
        {
            return Ok(Grants::default());
        }
        Err(_) => return Err(ERROR),
    };
    let text = std::str::from_utf8(&bytes).map_err(|_| ERROR)?;
    let config: toml::Value = toml::from_str(text).map_err(|_| ERROR)?;
    let Some(events) = config.get("events") else {
        return Ok(Grants::default());
    };
    let events = events.as_table().ok_or(ERROR)?;
    let Some(values) = events.get("persona_router") else {
        return Ok(Grants::default());
    };
    let entries: Vec<Entry> = values.clone().try_into().map_err(|_| ERROR)?;
    let mut pairs = BTreeSet::new();
    for entry in &entries {
        let personas: BTreeSet<_> = entry.personas.iter().cloned().collect();
        if !identifier(&entry.binding)
            || !identifier(&entry.workflow)
            || !(identifier(&entry.caller) || entry.caller == noko_workflow::LOCAL_OWNER)
            || !identifier(&entry.tenant)
            || !identifier(&entry.scope)
            || personas.is_empty()
            || personas.len() > 64
            || personas.len() != entry.personas.len()
            || personas
                .iter()
                .any(|persona| !identifier(persona) || !catalog.contains(persona))
            || !pairs.insert((entry.binding.clone(), entry.workflow.clone()))
        {
            return Err(ERROR);
        }
    }
    Ok(Grants(entries))
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn validates_config_and_exact_binding() {
        let home = tempfile::tempdir().unwrap();
        let dir = home.path().join(".config/noko");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("config.toml");
        let entry = "[[events.persona_router]]\nbinding='a'\nworkflow='work'\ncaller='local:owner'\ntenant='source'\nscope='a'\npersonas=['alpha']\n";
        std::fs::write(&path, entry).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let catalog = ["alpha".to_string()].into();
        assert!(
            load(home.path(), &catalog)
                .unwrap()
                .select("a", "work", "local:owner")
                .is_some()
        );
        assert!(
            load(home.path(), &catalog)
                .unwrap()
                .select("b", "work", "local:owner")
                .is_none()
        );
        assert!(
            load(home.path(), &catalog)
                .unwrap()
                .select("a", "other", "local:owner")
                .is_none()
        );
        assert!(load(home.path(), &BTreeSet::new()).is_err());
        std::fs::write(&path, format!("{entry}\n{entry}")).unwrap();
        assert!(load(home.path(), &catalog).is_err());
        std::fs::write(&path, entry.replace("binding='a'", "binding='bad/id'")).unwrap();
        assert!(load(home.path(), &catalog).is_err());
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert!(load(home.path(), &catalog).is_err());
    }
}
