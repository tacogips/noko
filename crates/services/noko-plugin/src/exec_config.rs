//! Shared execution policy configuration merging.
use toml::{Value, map::Map};

/// Merge user and project policy without allowing project relaxations.
pub fn effective(
    mut user: Map<String, Value>,
    project: &Map<String, Value>,
) -> Result<Map<String, Value>, String> {
    let local = project
        .get("plugin")
        .and_then(Value::as_table)
        .and_then(|p| p.get("exec"))
        .and_then(Value::as_table);
    let exec = table(table(&mut user, "plugin")?, "exec")?;
    if let Some(local) = local {
        if let Some(value) = local.get("denied_commands") {
            let project_rules = value.as_array().ok_or("invalid denied_commands")?;
            let rules = exec
                .entry("denied_commands")
                .or_insert_with(|| Value::Array(Vec::new()))
                .as_array_mut()
                .ok_or("invalid denied_commands")?;
            for rule in project_rules {
                let text = rule
                    .as_str()
                    .filter(|s| valid_rule(s))
                    .ok_or("invalid denied_commands")?;
                if !rules.iter().any(|existing| existing.as_str() == Some(text)) {
                    rules.push(Value::String(text.to_owned()));
                }
            }
        }
        if let Some(value) = local.get("auto_install") {
            let enabled = value.as_bool().ok_or("invalid auto_install")?;
            if !enabled {
                exec.insert("auto_install".into(), Value::Boolean(false));
            }
        }
    }
    if exec
        .get("auto_install")
        .is_some_and(|value| !value.is_bool())
    {
        return Err("invalid auto_install".into());
    }
    Ok(user)
}

/// Validate a denied command rule.
pub fn valid_rule(rule: &str) -> bool {
    !rule.is_empty()
        && rule.split(' ').all(|part| {
            !part.is_empty()
                && part
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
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

#[cfg(test)]
mod tests {
    use super::*;

    fn config(input: &str) -> Map<String, Value> {
        input.parse::<Value>().unwrap().as_table().unwrap().clone()
    }

    #[test]
    fn project_can_only_restrict_and_denials_are_deduplicated() {
        let user = config("[plugin.exec]\nauto_install = false\ndenied_commands = ['delete']\n");
        let project = config(
            "[plugin.exec]\nauto_install = true\ndenied_commands = ['delete', 'remove all']\n",
        );
        let result = effective(user, &project).unwrap();
        let exec = result["plugin"]["exec"].as_table().unwrap();
        assert_eq!(exec["auto_install"].as_bool(), Some(false));
        assert_eq!(exec["denied_commands"].as_array().unwrap().len(), 2);
    }

    #[test]
    fn rejects_invalid_project_rules() {
        let project = config("[plugin.exec]\ndenied_commands = ['invalid;rule']\n");
        assert_eq!(
            effective(Map::new(), &project).unwrap_err(),
            "invalid denied_commands"
        );
    }

    #[test]
    fn rejects_non_boolean_user_auto_install() {
        let user = config("[plugin.exec]\nauto_install = 'yes'\n");
        assert_eq!(
            effective(user, &Map::new()).unwrap_err(),
            "invalid auto_install"
        );
    }

    #[test]
    fn project_can_disable_user_auto_install() {
        let user = config("[plugin.exec]\nauto_install = true\n");
        let project = config("[plugin.exec]\nauto_install = false\n");
        let result = effective(user, &project).unwrap();
        assert_eq!(
            result["plugin"]["exec"]["auto_install"].as_bool(),
            Some(false)
        );
    }

    #[test]
    fn rejects_non_array_denied_commands() {
        let project = config("[plugin.exec]\ndenied_commands = 'delete'\n");
        assert_eq!(
            effective(Map::new(), &project).unwrap_err(),
            "invalid denied_commands"
        );
        let user = config("[plugin.exec]\ndenied_commands = 'delete'\n");
        let project = config("[plugin.exec]\ndenied_commands = ['remove']\n");
        assert_eq!(
            effective(user, &project).unwrap_err(),
            "invalid denied_commands"
        );
    }
}
