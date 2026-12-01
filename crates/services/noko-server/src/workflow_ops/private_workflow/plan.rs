use noko_session::outputschema::{ValidatorOptions, validate_output};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Plan {
    pub workflow_id: String,
    #[serde(default = "default_root")]
    pub definition_root: String,
    #[serde(default)]
    pub variables: Map<String, Value>,
    pub output_schema: Map<String, Value>,
    pub max_steps: Option<u32>,
    pub max_concurrency: Option<u32>,
    pub timeout_seconds: Option<u64>,
    pub x_usage_scope: Option<String>,
    pub failure_stages: Option<BTreeMap<String, String>>,
    pub cache_spaces: Option<Vec<String>>,
    pub temporary_storage_mi_b: Option<u32>,
    pub entry_step_id: Option<String>,
}
fn default_root() -> String {
    "/app/workflows".into()
}
fn identifier(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 128
        && s.as_bytes()[0].is_ascii_alphanumeric()
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
}
fn label(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 48
        && s.as_bytes()[0].is_ascii_lowercase()
        && s.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}
impl Plan {
    pub fn parse(value: Value) -> Result<Self, ()> {
        let p: Self = serde_json::from_value(value).map_err(|_| ())?;
        let root = &p.definition_root;
        let schema = Value::Object(p.output_schema.clone());
        if !identifier(&p.workflow_id) || matches!(p.workflow_id.as_str(), "." | "..")
            || !root.starts_with('/') || root == "/" || root.contains('\0')
            || root.split('/').skip(1).any(|part| part.is_empty() || matches!(part, "." | ".."))
            || !(1..=10_000).contains(&p.max_steps.unwrap_or(1000))
            || !(1..=16).contains(&p.max_concurrency.unwrap_or(4))
            || !(1..=3600).contains(&p.timeout_seconds.unwrap_or(600))
            || p.temporary_storage_mi_b.is_some_and(|n| !(64..=4096).contains(&n))
            || p.entry_step_id.as_deref().is_some_and(|s| !identifier(s))
            || p.x_usage_scope.as_deref().is_some_and(|s| s.is_empty() || s.len() > 128 || !s.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b)))
            || p.failure_stages.as_ref().is_some_and(|m| m.len() > 32 || m.iter().any(|(k,v)| !identifier(k) || !label(v)))
            // No cache implementation is wired into this host boundary yet.
            || p.cache_spaces.as_ref().is_some_and(|v| !v.is_empty())
            || serde_json::to_vec(&schema).map_err(|_| ())?.len() > 1_000_000
            || validate_output(&schema, &serde_json::json!({}), true, &ValidatorOptions::default()).is_err()
        {
            return Err(());
        }
        Ok(p)
    }
}
pub(super) fn validate_environment(env: &BTreeMap<String, String>) -> Result<(), ()> {
    let reserved = [
        "HOME",
        "PATH",
        "TMPDIR",
        "TMP",
        "TEMP",
        "ENV",
        "BASH_ENV",
        "ZDOTDIR",
        "NODE_OPTIONS",
        "NODE_PATH",
        "PERL5OPT",
        "RUBYOPT",
        "JAVA_TOOL_OPTIONS",
        "_JAVA_OPTIONS",
    ];
    if env.len() > 64 {
        return Err(());
    }
    for (name, value) in env {
        if name.is_empty()
            || name.len() > 128
            || !name.as_bytes()[0].is_ascii_uppercase()
            || !name
                .bytes()
                .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_')
            || reserved.contains(&name.as_str())
            || ["RIELA_", "NOKO_", "LD_", "DYLD_", "PYTHON", "SWIFT_"]
                .iter()
                .any(|p| name.starts_with(p))
            || value.is_empty()
            || value.contains('\0')
            || value.len() > 1_000_000
        {
            return Err(());
        }
    }
    Ok(())
}
pub(super) fn unique_credentials(
    credentials: &BTreeMap<String, String>,
    env: &BTreeMap<String, String>,
) -> bool {
    let mut seen = BTreeSet::new();
    credentials.iter().all(|(target, value)| {
        !target.is_empty()
            && !target.starts_with('/')
            && !target.split('/').any(|s| matches!(s, "" | "." | ".."))
            && !target.bytes().any(|b| b < 32 || b == 127)
            && seen.insert(target)
            && !value.is_empty()
            && value.len() <= 1_000_000
            && !value.contains('\0')
    }) && env.len() <= 64
}
