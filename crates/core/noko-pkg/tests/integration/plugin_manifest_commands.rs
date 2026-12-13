use noko_pkg::plugin_manifest::PluginManifest;

const BASE: &str = "id = 'fixture'\nname = 'Fixture'\nversion = '1.0.0'\n";
const COMMAND: &str = "\n[[commands]]\nname = 'list'\nexecutable = 'bin/list'\nargs = ['--fixed']\ndescription = 'List items'\nhost_scopes = ['read']\ntimeout_seconds = 120\n[[commands.flags]]\nname = 'verbose'\ntakes_value = false\nrepeatable = true\n";

#[test]
fn commands_round_trip_through_canonical_metadata() {
    let manifest = PluginManifest::decode(&format!("{BASE}{COMMAND}")).unwrap();
    let metadata = manifest.canonical_metadata().unwrap();
    let decoded: PluginManifest = serde_json::from_value(metadata).unwrap();
    assert_eq!(manifest, decoded);
    assert_eq!(
        manifest.commands.unwrap()[0].flags.as_ref().unwrap().len(),
        1
    );
}

#[test]
fn empty_flags_are_explicit_and_mixed_empty_tables_are_rejected() {
    for flags in ["flags = []", "[[commands.flags]]"] {
        let input =
            format!("{BASE}\n[[commands]]\nname = 'list'\nexecutable = 'bin/list'\n{flags}\n");
        let manifest = PluginManifest::decode(&input).unwrap();
        let decoded: PluginManifest =
            serde_json::from_value(manifest.canonical_metadata().unwrap()).unwrap();
        assert_eq!(decoded.commands.unwrap()[0].flags, Some(vec![]));
    }
    let input = format!("{BASE}{COMMAND}[[commands.flags]]\n");
    assert!(PluginManifest::decode(&input).is_err());
}

#[test]
fn unknown_nested_keys_are_rejected() {
    let command =
        format!("{BASE}\n[[commands]]\nname = 'list'\nexecutable = 'bin/list'\nunknown = true\n");
    let flag = format!("{BASE}{COMMAND}unknown = true\n");
    assert!(PluginManifest::decode(&command).is_err());
    assert!(PluginManifest::decode(&flag).is_err());
}

#[test]
fn invalid_commands_are_rejected() {
    for suffix in [
        "[[commands]]\nname = 'list'\nexecutable = 'bin/list'\n[[commands]]\nname = 'list'\nexecutable = 'bin/list'\n",
        "[[commands]]\nname = 'Bad'\nexecutable = 'bin/list'\n",
        "[[commands]]\nname = 'noko'\nexecutable = 'bin/list'\n",
        "[[commands]]\nname = 'apple-tool'\nexecutable = 'bin/list'\n",
        "[[commands]]\nname = 'kaiba-tool'\nexecutable = 'bin/list'\n",
        "[[commands]]\nname = 'monja-tool'\nexecutable = 'bin/list'\n",
        "[[commands]]\nname = 'list'\nexecutable = 'bin/list'\ndescription = \"line\\nbreak\"\n",
        "[[commands]]\nname = 'list'\nexecutable = 'bin/list'\ndescription = \"line\\u007Fbreak\"\n",
        "[[commands]]\nname = 'list'\nexecutable = '../escape'\n",
        "[[commands]]\nname = 'list'\nexecutable = 'bin/list'\ntimeout_seconds = 0\n",
        "[[commands]]\nname = 'list'\nexecutable = 'bin/list'\ntimeout_seconds = 3601\n",
        "[[commands]]\nname = 'list'\nexecutable = 'bin/list'\ndescription = 'line\tbreak'\n",
        "[[commands]]\nname = 'list'\nexecutable = 'bin/list'\n[[commands.flags]]\nname = 'Bad'\ntakes_value = false\n",
        "[[commands]]\nname = 'list'\nexecutable = 'bin/list'\n[[commands.flags]]\nname = 'flag'\ntakes_value = false\n[[commands.flags]]\nname = 'flag'\ntakes_value = true\n",
    ] {
        assert!(
            PluginManifest::decode(&format!("{BASE}{suffix}")).is_err(),
            "{suffix}"
        );
    }
    let long = format!(
        "{BASE}[[commands]]\nname = 'list'\nexecutable = 'bin/list'\ndescription = '{}'\n",
        "x".repeat(513)
    );
    assert!(PluginManifest::decode(&long).is_err());
}

#[test]
fn absent_commands_preserve_canonical_metadata() {
    let manifest = PluginManifest::decode(BASE).unwrap();
    assert_eq!(
        serde_json::to_string(&manifest.canonical_metadata().unwrap()).unwrap(),
        r#"{"id":"fixture","name":"Fixture","version":"1.0.0"}"#
    );
}

#[cfg(unix)]
#[test]
fn package_archive_with_commands_materializes() {
    use noko_pkg::{
        archive::{self, ArchiveMethod},
        materialize,
    };
    use std::{fs, os::unix::fs::PermissionsExt};
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let source = base.join("source");
    fs::create_dir(&source).unwrap();
    fs::write(source.join("noko-plugin.toml"), format!("{BASE}{COMMAND}")).unwrap();
    fs::create_dir(source.join("bin")).unwrap();
    fs::write(source.join("bin/list"), b"binary").unwrap();
    fs::set_permissions(source.join("bin/list"), fs::Permissions::from_mode(0o755)).unwrap();
    let archive = base.join("package.zip");
    archive::pack_package_archive(&source, &archive, ArchiveMethod::Store, None).unwrap();
    materialize::archive(&archive, &base, None, None).unwrap();
}

#[cfg(unix)]
#[test]
fn commands_require_a_shipped_owner_executable_file() {
    use noko_pkg::{integrity::inspect_package, materialize};
    use std::{fs, os::unix::fs::PermissionsExt};
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let source = base.join("source");
    fs::create_dir(&source).unwrap();
    fs::write(
        source.join("noko-plugin.toml"),
        format!("{BASE}[[commands]]\nname = 'list'\nexecutable = 'noko-gmail-reader'\n"),
    )
    .unwrap();
    assert!(!inspect_package(&source).unwrap().action_payloads_covered());
    assert!(materialize::source(&source, &base, None).is_err());
    let executable = source.join("noko-gmail-reader");
    fs::write(&executable, b"binary").unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(!inspect_package(&source).unwrap().action_payloads_covered());
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(inspect_package(&source).unwrap().action_payloads_covered());
    materialize::source(&source, &base, None).unwrap();
}
