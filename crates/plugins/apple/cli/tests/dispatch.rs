use noko_plugin_apple_cli::dispatch;
use noko_plugin_apple_core::{AppleError, AppleRole};
use noko_plugin_apple_gql::{OperationKind, ResolverRegistry};
use noko_plugin_apple_native::{NativeCapabilities, PermissionEntry};
use serde_json::{Map, Value, json};

struct Fake;
impl NativeCapabilities for Fake {
    fn permissions_status(&self) -> Result<Vec<PermissionEntry>, AppleError> {
        Ok(Vec::new())
    }
}
impl ResolverRegistry for Fake {
    fn contains(&self, _: OperationKind, _: &str) -> bool {
        true
    }
    fn resolve(
        &self,
        _: OperationKind,
        _: &str,
        _: Map<String, Value>,
    ) -> Result<Value, AppleError> {
        Ok(json!([]))
    }
}
fn run(role: AppleRole, args: &[&str]) -> noko_plugin_apple_cli::Response {
    dispatch(
        role,
        &args.iter().map(|s| (*s).to_string()).collect::<Vec<_>>(),
        &Default::default(),
        &Fake,
        &Fake,
    )
}
#[test]
fn reader_rejects_mutations_and_private_audio() {
    for args in [
        vec![
            "graphql",
            "--query",
            "mutation { deleteNote(id: \"x\") { id } }",
        ],
        vec!["__phone-audio-player"],
        vec!["__phone-audio-listener"],
    ] {
        let response = run(AppleRole::Reader, &args);
        if args[0] == "graphql" {
            assert_eq!(response.exit_code, 4);
            assert!(response.output.contains("WRITE_DISABLED_IN_READER"));
        } else {
            assert_eq!(response.exit_code, 2);
        }
    }
}
#[test]
fn schemas_and_global_flags() {
    let reader = run(AppleRole::Reader, &["schema", "print"]);
    assert!(!reader.output.contains("type Mutation"));
    let full = run(AppleRole::Full, &["schema", "print"]);
    assert!(full.output.contains("type Mutation"));
    for args in [
        vec!["--pretty", "schema", "print"],
        vec!["schema", "--pretty", "print"],
        vec!["schema", "print", "--pretty"],
    ] {
        assert_eq!(run(AppleRole::Full, &args).exit_code, 0);
    }
    for flag in ["--help", "--version"] {
        let response = run(AppleRole::Reader, &[flag]);
        assert_eq!(response.exit_code, 0);
        assert!(!response.output.contains("gateway"));
    }
}

#[test]
fn reader_rejects_every_catalogued_mutation() {
    for entry in noko_plugin_apple_schema::AppleSchema::for_role(AppleRole::Full)
        .entries()
        .iter()
        .filter(|entry| entry.kind == OperationKind::Mutation)
    {
        let query = format!("mutation {{ {} }}", entry.name);
        let response = run(AppleRole::Reader, &["graphql", "--query", &query]);
        assert_eq!(response.exit_code, 4, "{}: {}", entry.name, response.output);
        assert!(response.output.contains("WRITE_DISABLED_IN_READER"));
    }
}

#[cfg(unix)]
#[test]
fn global_flags_work_in_all_positions_and_respect_terminator() {
    use std::os::unix::fs::PermissionsExt;

    let dir = tempfile::tempdir().unwrap();
    let config = dir.path().join("config.toml");
    std::fs::write(&config, "").unwrap();
    std::fs::set_permissions(&config, std::fs::Permissions::from_mode(0o600)).unwrap();
    let path = config.to_str().unwrap();
    for args in [
        vec!["--config", path, "config", "validate"],
        vec!["config", "--config", path, "validate"],
        vec!["config", "validate", "--config", path],
    ] {
        let env = [(
            "HOME".to_string(),
            dir.path().to_string_lossy().into_owned(),
        )]
        .into_iter()
        .collect();
        let response = dispatch(
            AppleRole::Full,
            &args.iter().map(|arg| (*arg).to_owned()).collect::<Vec<_>>(),
            &env,
            &Fake,
            &Fake,
        );
        assert_eq!(response.exit_code, 0, "{args:?}: {}", response.output);
        assert!(response.output.contains("valid"));
    }
    for flag in ["--version", "--help", "-h"] {
        for args in [
            vec![flag, "schema", "print"],
            vec!["schema", flag, "print"],
            vec!["schema", "print", flag],
        ] {
            let response = run(AppleRole::Full, &args);
            assert_eq!(response.exit_code, 0, "{args:?}: {}", response.output);
            assert!(response.output.contains(if flag == "--version" {
                "version"
            } else {
                "Usage:"
            }));
        }
    }
    let response = run(AppleRole::Full, &["schema", "search", "--", "--help"]);
    assert_eq!(response.exit_code, 0);
    assert!(!response.output.contains("Usage:"));
}

#[test]
fn graphql_file_variables_and_operation_modes() {
    let dir = tempfile::Builder::new()
        .prefix("apple-query-")
        .tempdir_in(".")
        .unwrap();
    let path = dir.path().join("query.graphql");
    std::fs::write(&path, "query { calendars }").unwrap();
    let response = run(
        AppleRole::Full,
        &["graphql", "--query-file", path.to_str().unwrap()],
    );
    assert_eq!(response.exit_code, 0, "{}", response.output);

    let outside = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(outside.path(), "query { calendars }").unwrap();
    let response = run(
        AppleRole::Full,
        &["graphql", "--query-file", outside.path().to_str().unwrap()],
    );
    assert_eq!(response.exit_code, 2, "{}", response.output);

    let response = run(
        AppleRole::Full,
        &[
            "graphql",
            "--query",
            "query { calendars }",
            "--variables",
            "{}",
        ],
    );
    assert_eq!(response.exit_code, 0, "{}", response.output);
    let response = run(
        AppleRole::Full,
        &[
            "graphql",
            "--query",
            "query { calendars }",
            "--variables",
            "{",
        ],
    );
    assert_eq!(response.exit_code, 2, "{}", response.output);
    let response = run(
        AppleRole::Full,
        &["graphql", "operation", "calendars", "--variables", "{}"],
    );
    assert_eq!(response.exit_code, 0, "{}", response.output);
}
