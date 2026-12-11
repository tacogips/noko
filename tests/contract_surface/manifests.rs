use std::{fs, path::PathBuf};

#[test]
fn plugin_manifest_contract() {
    let plugins = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("crates/plugins");
    let mut files: Vec<_> = fs::read_dir(plugins)
        .expect("plugins directory")
        .map(|entry| {
            entry
                .expect("plugin directory")
                .path()
                .join("noko-plugin.toml")
        })
        .filter(|path| path.is_file())
        .collect();
    files.sort();
    let mut entries = Vec::new();
    for path in &files {
        let value: toml::Value = fs::read_to_string(path)
            .expect("manifest")
            .parse()
            .expect("manifest TOML");
        let id = value["id"].as_str().expect("id");
        let version = value["version"].as_str().expect("version");
        assert_ne!(id, "apple", "D16 excludes the apple plugin");
        let names = |key: &str| {
            let mut names: Vec<_> = value
                .get(key)
                .and_then(toml::Value::as_array)
                .into_iter()
                .flatten()
                .map(|entry| {
                    if key == "platforms" {
                        entry.as_str().expect("platform")
                    } else {
                        entry["name"].as_str().expect("name")
                    }
                })
                .collect();
            names.sort_unstable();
            names.join(",")
        };
        entries.push(format!(
            "{id}\t{version}\tactions={}\tcommands={}\tevents={}\tplatforms={}",
            names("actions"),
            names("commands"),
            names("events"),
            names("platforms")
        ));
    }
    entries.sort();
    super::compare_contract("plugin-manifests.txt", &(entries.join("\n") + "\n"));
    let ledger: toml::Value = fs::read_to_string(
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("testdata/contracts/gaps.toml"),
    )
    .expect("gap ledger")
    .parse()
    .expect("gap ledger TOML");
    assert_eq!(
        ledger["manifest_expected"].as_integer(),
        Some(21),
        "manifest expectation changed"
    );
    assert_eq!(files.len(), 21, "plugin manifest count changed");
}
