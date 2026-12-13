use noko_pkg::{error::DecodeError, plugin_manifest::PluginManifest};

const BASE: &str = r#"
id = "fixture"
name = "Fixture"
version = "1.0.0"
[[events]]
name = "relay"
on = ["source.stream"]
executable = "bin/relay"
mode = "stream"
network = "egress"
env = ["WEBHOOKY_TOKEN"]
timeout_seconds = 86400
"#;

#[test]
fn stream_event_round_trips_and_webhooky_decodes() {
    let manifest = PluginManifest::decode(BASE).unwrap();
    let event = &manifest.events.as_ref().unwrap()[0];
    assert_eq!(event.mode.as_deref(), Some("stream"));
    assert_eq!(event.network.as_deref(), Some("egress"));
    assert_eq!(event.env.as_deref().unwrap(), ["WEBHOOKY_TOKEN"]);
    let encoded = toml::to_string(&manifest).unwrap();
    assert_eq!(PluginManifest::decode(&encoded).unwrap(), manifest);
    let webhooky = include_str!("../../../../plugins/webhooky/noko-plugin.toml");
    let manifest = PluginManifest::decode(webhooky).unwrap();
    assert!(
        manifest
            .events
            .unwrap()
            .iter()
            .any(|event| event.mode.as_deref() == Some("stream"))
    );
}

#[test]
fn legacy_canonical_metadata_is_unchanged() {
    let source = r#"id = "fixture"
name = "Fixture"
version = "1.0.0"
[[events]]
name = "relay"
on = ["source.created"]
executable = "bin/relay"
"#;
    let manifest = PluginManifest::decode(source).unwrap();
    assert_eq!(
        manifest.canonical_metadata().unwrap().to_string(),
        r#"{"events":[{"executable":"bin/relay","name":"relay","on":["source.created"]}],"id":"fixture","name":"Fixture","version":"1.0.0"}"#
    );
}

#[test]
fn rejects_invalid_grants_and_stream_contracts() {
    for replacement in [
        "env = [\"PATH\"]".to_owned(),
        "env = [\"NOKO_PLUGIN_X\"]".to_owned(),
        "env = [\"LD_PRELOAD\"]".to_owned(),
        "env = [\"lowercase\"]".to_owned(),
        "env = [\"TOKEN\", \"TOKEN\"]".to_owned(),
        format!(
            "env = [{}]",
            (0..33)
                .map(|n| format!("\"VAR_{n}\""))
                .collect::<Vec<_>>()
                .join(", ")
        ),
    ] {
        assert_eq!(
            PluginManifest::decode(&BASE.replace("env = [\"WEBHOOKY_TOKEN\"]", &replacement)),
            Err(DecodeError::Invalid("invalid events.env".into())),
            "{replacement}"
        );
    }
    for (source, reason) in [
        (
            BASE.replace("source.stream", "source.created"),
            "invalid events.on",
        ),
        (
            BASE.replace("mode = \"stream\"", "mode = \"oneshot\""),
            "invalid events.on",
        ),
        (
            BASE.replace("86400", "86401"),
            "invalid events.timeout_seconds",
        ),
        (
            BASE.replace("mode = \"stream\"", "mode = \"invalid\""),
            "invalid events.mode",
        ),
        (
            BASE.replace("network = \"egress\"", "network = \"invalid\""),
            "invalid events.network",
        ),
    ] {
        assert_eq!(
            PluginManifest::decode(&source),
            Err(DecodeError::Invalid(reason.into()))
        );
    }
    assert!(matches!(
        PluginManifest::decode(&format!("{BASE}\nunknown = true\n")),
        Err(DecodeError::UnsupportedKey { .. })
    ));
}

#[test]
fn event_timeout_boundaries_and_network_defaults() {
    for (mode, event, limit) in [
        ("oneshot", "session.completed", 3600),
        ("stream", "source.stream", 86400),
    ] {
        let base = BASE
            .replace("source.stream", event)
            .replace("mode = \"stream\"", &format!("mode = \"{mode}\""));
        assert!(PluginManifest::decode(&base.replace("86400", &limit.to_string())).is_ok());
        assert_eq!(
            PluginManifest::decode(&base.replace("86400", &(limit + 1).to_string())),
            Err(DecodeError::Invalid(
                "invalid events.timeout_seconds".into()
            ))
        );
    }
    let omitted = PluginManifest::decode(&BASE.replace("network = \"egress\"\n", "")).unwrap();
    assert_eq!(omitted.events.unwrap()[0].network, None);
    let none = PluginManifest::decode(&BASE.replace("network = \"egress\"", "network = \"none\""))
        .unwrap();
    assert_eq!(none.events.unwrap()[0].network.as_deref(), Some("none"));
}
