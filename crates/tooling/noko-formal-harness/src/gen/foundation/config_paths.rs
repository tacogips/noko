//! Inputs for config-only path resolution (`Foundation.ConfigPaths`).
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn abs_or_bad_path() -> BoxedStrategy<String> {
    prop_oneof![
        Just("/opt/user".into()),
        Just("/opt/noko/xdg".into()),
        Just("/opt/noko/xdg/".into()),
        Just("/opt/noko/app..data".into()),
        Just("/opt/noko/app..data/noko.sqlite".into()),
        Just("/opt/noko/../escape".into()),
        Just("relative/path".into()),
        Just("".into()),
        Just("/opt/noko/\\escape".into()),
        Just("/opt/noko/\0bad".into()),
        "/[a-z]{1,8}/[a-z0-9._-]{1,12}",
        "[a-z]{1,6}/[a-z0-9]{1,8}",
    ]
    .boxed()
}

fn catalog_url() -> BoxedStrategy<Option<String>> {
    prop_oneof![
        Just(None),
        Just(Some("https://example.com/catalog".into())),
        Just(Some("https://[2001:db8::1]/".into())),
        Just(Some("http://localhost:8080/catalog".into())),
        Just(Some("http://127.0.0.1/catalog".into())),
        Just(Some("http://[::1]:8080/".into())),
        Just(Some("http://example.com".into())),
        Just(Some("http://localhost@evil".into())),
        Just(Some("https://example.com:65536".into())),
        Just(Some("https://999.0.0.1".into())),
    ]
    .boxed()
}

fn container_runtime() -> BoxedStrategy<Option<String>> {
    prop_oneof![
        Just(None),
        Just(Some("docker".into())),
        Just(Some("podman".into())),
        Just(Some("apple-container".into())),
        Just(Some("rkt".into())),
    ]
    .boxed()
}

fn empty_container() -> Value {
    json!({"profile": null, "runtime": null, "image": null})
}

fn empty_config() -> Value {
    json!({
        "database": null,
        "artifactRoot": null,
        "eventRoot": null,
        "webAuthRoot": null,
        "pluginCatalogUrl": null,
        "gitExecutable": null,
        "voiceHelperPath": null,
        "defaultContainer": empty_container(),
    })
}

fn config_strategy() -> BoxedStrategy<Option<Value>> {
    let opt_path = prop::option::of(abs_or_bad_path());
    let opt_str = prop::option::of(prop_oneof![Just("default"), Just("alpine:3")]);
    prop::option::of(
        (
            opt_path.clone(),
            opt_path.clone(),
            opt_path.clone(),
            opt_path.clone(),
            catalog_url(),
            opt_path.clone(),
            opt_path,
            (opt_str.clone(), container_runtime(), opt_str),
        )
            .prop_map(
                |(db, art, ev, web, url, git, voice, (profile, runtime, image))| {
                    json!({
                        "database": db,
                        "artifactRoot": art,
                        "eventRoot": ev,
                        "webAuthRoot": web,
                        "pluginCatalogUrl": url,
                        "gitExecutable": git,
                        "voiceHelperPath": voice,
                        "defaultContainer": {
                            "profile": profile,
                            "runtime": runtime,
                            "image": image,
                        },
                    })
                },
            ),
    )
    .boxed()
}

pub fn boundaries(f: &str) -> Vec<Value> {
    match f {
        "isValidAbsPath" => [
            "/opt/user",
            "/opt/noko/app..data",
            "/opt/noko/../bad",
            "relative",
            "",
            "/opt/noko/\\bad",
            "/opt/noko/\0bad",
        ]
        .iter()
        .map(|p| json!({"path": p}))
        .collect(),
        "resolveConfigPath" => vec![
            // XDG precedence over HOME
            json!({"xdgConfigHome": "/xdg", "home": "/opt/user"}),
            json!({"xdgConfigHome": "/xdg/", "home": "/opt/user"}),
            // Empty or absent XDG falls back to HOME
            json!({"xdgConfigHome": null, "home": "/opt/user"}),
            json!({"xdgConfigHome": "", "home": "/opt/user"}),
            // Invalid relative/traversal XDG fails closed without falling back to HOME
            json!({"xdgConfigHome": "relative/xdg", "home": "/opt/user"}),
            json!({"xdgConfigHome": "/opt/noko/../escape", "home": "/opt/user"}),
            json!({"xdgConfigHome": "/opt/noko/\0bad", "home": "/opt/user"}),
            // Missing or invalid HOME fails closed
            json!({"xdgConfigHome": null, "home": null}),
            json!({"xdgConfigHome": "", "home": null}),
            json!({"xdgConfigHome": null, "home": "relative"}),
        ],
        "resolveRuntimePaths" => vec![
            // Default paths (absent or empty config)
            json!({"home": "/opt/user", "config": null}),
            json!({"home": "/opt/user", "config": empty_config()}),
            // Valid overrides including app..data
            json!({"home": "/opt/user", "config": {
                "database": "/opt/noko/app..data/noko.sqlite",
                "artifactRoot": "/opt/noko/app..data/artifacts",
                "eventRoot": "/opt/noko/app..data/events",
                "webAuthRoot": "/opt/noko/app..data/web-auth",
                "pluginCatalogUrl": "https://example.com/catalog",
                "gitExecutable": "/usr/bin/git",
                "voiceHelperPath": "/usr/local/bin/voice",
                "defaultContainer": {"profile": "p", "runtime": "docker", "image": "alpine:3"},
            }}),
            // Relative/traversal config overrides rejected
            json!({"home": "/opt/user", "config": {
                "database": "relative.sqlite",
                "artifactRoot": null,
                "eventRoot": null,
                "webAuthRoot": null,
                "pluginCatalogUrl": null,
                "gitExecutable": null,
                "voiceHelperPath": null,
                "defaultContainer": empty_container(),
            }}),
            json!({"home": "/opt/user", "config": {
                "database": "/opt/noko/../escape.sqlite",
                "artifactRoot": null,
                "eventRoot": null,
                "webAuthRoot": null,
                "pluginCatalogUrl": null,
                "gitExecutable": null,
                "voiceHelperPath": null,
                "defaultContainer": empty_container(),
            }}),
            // Invalid catalog URL and invalid runtime
            json!({"home": "/opt/user", "config": {
                "database": null,
                "artifactRoot": null,
                "eventRoot": null,
                "webAuthRoot": null,
                "pluginCatalogUrl": "http://example.com/catalog",
                "gitExecutable": null,
                "voiceHelperPath": null,
                "defaultContainer": empty_container(),
            }}),
            json!({"home": "/opt/user", "config": {
                "database": null,
                "artifactRoot": null,
                "eventRoot": null,
                "webAuthRoot": null,
                "pluginCatalogUrl": null,
                "gitExecutable": null,
                "voiceHelperPath": null,
                "defaultContainer": {"profile": null, "runtime": "rkt", "image": null},
            }}),
            // Invalid HOME fails closed
            json!({"home": "relative", "config": null}),
        ],
        _ => vec![],
    }
}

pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    match f {
        "isValidAbsPath" => Some(
            abs_or_bad_path()
                .prop_map(|path| json!({"path": path}))
                .boxed(),
        ),
        "resolveConfigPath" => Some(
            (
                prop::option::of(abs_or_bad_path()),
                prop::option::of(abs_or_bad_path()),
            )
                .prop_map(|(xdg, home)| json!({"xdgConfigHome": xdg, "home": home}))
                .boxed(),
        ),
        "resolveRuntimePaths" => Some(
            (abs_or_bad_path(), config_strategy())
                .prop_map(|(home, config)| json!({"home": home, "config": config}))
                .boxed(),
        ),
        _ => None,
    }
}

pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}

pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}

pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Foundation.ConfigPaths",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
