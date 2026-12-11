//! Exercise the admitted-path overlap through public sandbox policy validation.
use crate::adapter::AdapterError;
use noko_sandbox::{
    HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy,
    validate_sandbox_policy,
};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
};

fn path(root: &Path, args: &Value, name: &str) -> Result<PathBuf, AdapterError> {
    let components: Vec<String> = serde_json::from_value(
        args.get(name)
            .cloned()
            .ok_or_else(|| AdapterError::Decode(name.into()))?,
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let mut result = root.to_path_buf();
    for component in components {
        if component.is_empty()
            || !component
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        {
            return Err(AdapterError::Domain(
                "path component outside fixture domain".into(),
            ));
        }
        result.push(component);
    }
    std::fs::create_dir_all(&result).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(result)
}
pub(super) fn overlap(args: &Value) -> Result<Value, AdapterError> {
    let temp = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let root = temp.path();
    let dir = |name: &str| -> Result<PathBuf, AdapterError> {
        let p = root.join(name);
        std::fs::create_dir(&p).map_err(|e| AdapterError::Rust(e.to_string()))?;
        Ok(p)
    };
    let app = dir("app")?;
    let owner = dir("owner")?;
    let state = dir("state")?;
    let work = dir("work")?;
    let base = dir("paths")?;
    let a = path(&base, args, "a")?;
    let b = path(&base, args, "b")?;
    let policy = SandboxPolicy {
        backend: SandboxBackend::Auto,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: work,
        read_paths: vec![],
        write_paths: vec![a],
        deny_write_paths: vec![],
        credential_paths: vec![b],
        environment: HashMap::new(),
    };
    let paths = HostPaths {
        app_root: app,
        owner_home: owner,
        state_dir: state,
    };
    match validate_sandbox_policy(&policy, &paths) {
        Ok(_) => Ok(json!(false)),
        Err(noko_sandbox::SandboxError::PolicyBlocked(
            "credential overlaps a writable sandbox path",
        )) => Ok(json!(true)),
        Err(e) => Err(AdapterError::Rust(e.to_string())),
    }
}

#[cfg(test)]
mod tests {
    use super::overlap;
    use serde_json::json;

    #[test]
    fn admitted_paths_distinguish_ancestor_and_sibling() {
        assert_eq!(
            overlap(&json!({"a":["a"],"b":["a","b"]})).unwrap(),
            json!(true)
        );
        assert_eq!(
            overlap(&json!({"a":["a"],"b":["b"]})).unwrap(),
            json!(false)
        );
        assert_eq!(overlap(&json!({"a":[],"b":["a"]})).unwrap(), json!(true));
    }

    #[test]
    fn generated_overlap_boundaries_replay_production() {
        let cases = crate::r#gen::boundaries("Services.ServerAuthSandbox", "overlaps");
        for required in [
            json!({"a":["a","child"],"b":["a"]}),
            json!({"a":["p1"],"b":["p10"]}),
            json!({"a":["p10"],"b":["p1"]}),
        ] {
            assert!(cases.contains(&required), "missing boundary: {required}");
        }
        for case in cases {
            let a = case["a"].as_array().unwrap();
            let b = case["b"].as_array().unwrap();
            let expected = a.starts_with(b) || b.starts_with(a);
            assert_eq!(overlap(&case).unwrap(), json!(expected), "case: {case}");
        }
    }

    #[test]
    fn rejects_noncanonical_components() {
        assert!(overlap(&json!({"a":[".."],"b":[]})).is_err());
    }
}
