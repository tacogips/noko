use noko_plugin::manifest::{
    Executable, ManifestError, Platform, PluginId, PluginManifest, RestartPolicy, SandboxMode,
};
use semver::Version;

const HEADER: &str = "id = 'fixture'\nname = 'Fictional Integration'\nversion = '1.2.3'\n";

const ALL_SECTIONS: &str = r#"
id = "fixture"
name = "Fictional Integration"
version = "2.1.3-beta.2+fixture"
min_noko_version = "1.0.0+minimum"
description = "Manifest fixture"
platforms = ["macos-arm64", "linux-x64"]

[[build]]
command = "cargo"
args = ["build", "--release"]
timeout_seconds = 1800

[[actions]]
name = "list"
executable = "noko-fixture-reader"
args = ["list", "value with spaces"]
workflow_ids = ["noko/fixture-list", "noko/fixture-enumerate"]
host_scopes = ["kv:read"]
description = "List fixture items"
sandbox = "bubblewrap"
timeout_seconds = 3600

[[events]]
name = "list"
on = ["session.completed"]
executable = "bin/list-events"
args = ["input"]
host_scopes = ["events:emit:fixture"]
timeout_seconds = 1

[[startup]]
name = "list"
executable = "bin/list-server"
restart_policy = "on-failure"
"#;

fn parse_fields(fields: &str) -> Result<PluginManifest, ManifestError> {
    PluginManifest::parse(&format!("{HEADER}{fields}"))
}

#[test]
fn admitted_sections_round_trip_and_preserve_entry_pins() {
    let manifest = PluginManifest::parse(ALL_SECTIONS).unwrap();
    assert_eq!(manifest.id().as_str(), "fixture");
    assert_eq!(manifest.name(), "Fictional Integration");
    assert_eq!(
        manifest.version(),
        &Version::parse("2.1.3-beta.2+fixture").unwrap()
    );
    assert_eq!(manifest.description(), Some("Manifest fixture"));
    assert_eq!(
        manifest.platforms(),
        Some([Platform::DarwinArm64, Platform::LinuxX64].as_slice())
    );

    let build = &manifest.build()[0];
    assert_eq!(build.command.as_str(), "cargo");
    assert_eq!(build.args, ["build", "--release"]);
    assert_eq!(build.timeout_seconds, Some(1800));

    let action = &manifest.actions()[0];
    assert_eq!(
        action.executable.shipped_binary_name(),
        Some("noko-fixture-reader")
    );
    assert_eq!(action.args, ["list", "value with spaces"]);
    assert_eq!(
        action.workflow_ids,
        ["noko/fixture-list", "noko/fixture-enumerate"]
    );
    assert_eq!(action.host_scopes, ["kv:read"]);
    assert_eq!(action.sandbox, SandboxMode::Bubblewrap);

    let event = &manifest.events()[0];
    assert_eq!(event.executable.as_str(), "bin/list-events");
    assert_eq!(event.executable.shipped_binary_name(), None);
    assert_eq!(event.on, ["session.completed"]);
    assert_eq!(
        manifest.startup()[0].restart_policy,
        RestartPolicy::OnFailure
    );

    let encoded = toml::to_string_pretty(&manifest).unwrap();
    assert_eq!(PluginManifest::parse(&encoded).unwrap(), manifest);
}

#[test]
fn activation_checks_typed_platform_and_semver_precedence() {
    let manifest = PluginManifest::parse(ALL_SECTIONS).unwrap();
    let release = Version::parse("1.0.0").unwrap();
    assert_eq!(manifest.validate_for(Platform::LinuxX64, &release), Ok(()));
    assert_eq!(
        manifest.validate_for(Platform::LinuxArm64, &release),
        Err(ManifestError::UnsupportedPlatform)
    );
    let prerelease = Version::parse("1.0.0-rc.2").unwrap();
    assert_eq!(
        manifest.validate_for(Platform::LinuxX64, &prerelease),
        Err(ManifestError::UnsupportedHostVersion)
    );
    let manifest = parse_fields("[[actions]]\nname = 'run'\nexecutable = 'bin/run'\n").unwrap();
    assert!(
        manifest
            .validate_for(Platform::LinuxArm64, &prerelease)
            .is_ok()
    );
    assert_eq!(manifest.actions()[0].sandbox, SandboxMode::Auto);
    assert!(manifest.actions()[0].host_scopes.is_empty());
}

#[test]
fn strict_tables_and_scalar_values_fail_without_exposing_input() {
    for template in [
        "unknown = 'fixture-secret-text'\n",
        "version = '9.9.9'\n",
        "platforms = ['windows-x64']\n",
        "min_noko_version = '1.0.0-01'\n",
        "[[build]]\ncommand = 'cargo'\nunknown = 'fixture-secret-text'\n",
        "[[actions]]\nname = 'run'\nexecutable = 'bin/run'\nsandbox = 'none'\n",
        "[[actions]]\nname = 'run'\nexecutable = 'bin/run'\nunknown = 'fixture-secret-text'\n",
        "[[events]]\nname = 'run'\nexecutable = 'bin/run'\non = ['session.completed']\nunknown = 'fixture-secret-text'\n",
        "[[startup]]\nname = 'run'\nexecutable = 'bin/run'\nunknown = 'fixture-secret-text'\n",
        "[[startup]]\nname = 'run'\nexecutable = 'bin/run'\nrestart_policy = 'sometimes'\n",
    ] {
        let error = parse_fields(template).unwrap_err();
        assert!(
            matches!(error, ManifestError::InvalidToml { .. }),
            "{template}"
        );
        assert!(!format!("{error:?} {error}").contains("fixture-secret-text"));
    }
    for version in ["v1.2.3", "1.2", "01.2.3", "1.2.3-01"] {
        let input = HEADER.replace("1.2.3", version);
        assert!(PluginManifest::parse(&input).is_err(), "{version}");
    }
}

#[test]
fn invalid_ids_paths_and_excluded_workflows_are_rejected() {
    for id in [
        "",
        "-suffix",
        "CAPS",
        "apple-clone",
        "kaiba-other",
        "monja",
        "noko",
        "all",
        "local",
    ] {
        assert_eq!(
            PluginId::parse(id),
            Err(ManifestError::InvalidPluginId),
            "{id}"
        );
        assert!(PluginManifest::parse(&HEADER.replace("'fixture'", &format!("'{id}'"))).is_err());
    }

    for executable in [
        "",
        "/bin/run",
        "../run",
        "bin/../run",
        "bin/./run",
        "bin//run",
        "bin/run/",
        "bin/r..n",
        "bin\\run",
        "C:run",
        "bin/run --flag",
        "bin/run;other",
        "bin/run\n",
        "bin/run\0",
    ] {
        assert_eq!(
            Executable::parse(executable),
            Err(ManifestError::InvalidExecutable),
            "{executable:?}"
        );
    }
    assert!(parse_fields("[[build]]\ncommand = '../cargo'\n").is_err());
    assert!(parse_fields("[[actions]]\nname = 'run'\nexecutable = '../run'\n").is_err());
    assert!(
        parse_fields(
            "[[events]]\nname = 'run'\nexecutable = '/bin/run'\non = ['session.completed']\n"
        )
        .is_err()
    );
    assert!(parse_fields("[[startup]]\nname = 'run'\nexecutable = 'bin/./run'\n").is_err());
    for id in ["kaiba/ambient", "noko/apple-contacts"] {
        let fields =
            format!("[[actions]]\nname = 'run'\nexecutable = 'bin/run'\nworkflow_ids = ['{id}']\n");
        assert_eq!(
            parse_fields(&fields),
            Err(ManifestError::ExcludedWorkflowId)
        );
    }
    for id in [
        "noko",
        "noko/",
        "noko/-flag",
        "noko/a/b",
        "noko/UPPER",
        "foreign/fixture",
        "noko/fixture name",
    ] {
        let fields =
            format!("[[actions]]\nname = 'run'\nexecutable = 'bin/run'\nworkflow_ids = ['{id}']\n");
        assert_eq!(
            parse_fields(&fields),
            Err(ManifestError::InvalidField {
                field: "actions.workflow_ids"
            })
        );
    }
}

#[test]
fn removed_namespaces_and_gateway_spellings_are_rejected() {
    for id in [
        "riela/fixture",
        "vemna/fixture",
        "riela/apple-contacts",
        "vemna/apple-contacts",
        "riela/calendar-search",
        "riela/event-create",
        "riela/web-collect",
        "riela/gmail-gateway-read",
        "riela/gmail-gateway-reader",
        "vemna/gmail-gateway-reader",
        "riela/x-gateway-write",
        "vemna/mail-gateway-read",
        "mail-gateway",
        "mail-gateway-read",
        "gmail-gateway-reader",
    ] {
        // A canonical sibling must not make a removed spelling admissible.
        for ids in [format!("'{id}'"), format!("'noko/fixture-run', '{id}'")] {
            let fields = format!(
                "[[actions]]\nname = 'run'\nexecutable = 'bin/run'\nworkflow_ids = [{ids}]\n"
            );
            assert_eq!(
                parse_fields(&fields),
                Err(ManifestError::InvalidField {
                    field: "actions.workflow_ids"
                }),
                "{id}"
            );
        }
    }
}

#[test]
fn duplicate_entries_and_invalid_limits_are_rejected() {
    for (entry, field) in [
        (
            "[[actions]]\nname = 'run'\nexecutable = 'bin/run'\n",
            "actions.name",
        ),
        (
            "[[events]]\nname = 'run'\nexecutable = 'bin/run'\non = ['session.completed']\n",
            "events.name",
        ),
        (
            "[[startup]]\nname = 'run'\nexecutable = 'bin/run'\n",
            "startup.name",
        ),
    ] {
        assert_eq!(
            parse_fields(&entry.repeat(2)),
            Err(ManifestError::Duplicate { field })
        );
    }
    let action_prefix = "[[actions]]\nname = 'run'\nexecutable = 'bin/run'\n";
    assert_eq!(
        parse_fields(&format!(
            "{action_prefix}workflow_ids = ['noko/run', 'noko/run']\n"
        )),
        Err(ManifestError::Duplicate {
            field: "actions.workflow_ids"
        })
    );
    let cross_action = format!(
        "{action_prefix}workflow_ids = ['noko/run']\n[[actions]]\nname = 'second'\nexecutable = 'bin/second'\nworkflow_ids = ['noko/run']\n"
    );
    assert_eq!(
        parse_fields(&cross_action),
        Err(ManifestError::Duplicate {
            field: "actions.workflow_ids"
        })
    );
    assert_eq!(
        parse_fields("platforms = ['macos-x64', 'darwin-x64']\n"),
        Err(ManifestError::Duplicate { field: "platforms" })
    );
    assert_eq!(
        parse_fields("platforms = []\n"),
        Err(ManifestError::InvalidField { field: "platforms" })
    );

    for (entry, field) in [
        (
            "[[build]]\ncommand = 'cargo'\ntimeout_seconds = 1801\n".to_owned(),
            "build.timeout_seconds",
        ),
        (
            format!("{action_prefix}timeout_seconds = 0\n"),
            "actions.timeout_seconds",
        ),
        (
            format!("{action_prefix}host_scopes = ['kv: read']\n"),
            "actions.host_scopes",
        ),
        (
            "[[events]]\nname = 'run'\nexecutable = 'bin/run'\non = []\n".to_owned(),
            "events.on",
        ),
    ] {
        assert_eq!(
            parse_fields(&entry),
            Err(ManifestError::InvalidField { field })
        );
    }
}

#[test]
fn standalone_credential_broker_cannot_be_a_runtime_hook() {
    const BARE: &str = "noko-meta-marketing-trusted-head-broker";
    for entry in ["actions", "events", "startup"] {
        let events = if entry == "events" {
            "on = ['session.completed']\n"
        } else {
            ""
        };
        for executable in [BARE.to_owned(), format!("bin/{BARE}")] {
            let fields =
                format!("[[{entry}]]\nname = 'run'\nexecutable = '{executable}'\n{events}");
            assert_eq!(parse_fields(&fields), Err(ManifestError::InvalidExecutable));
        }
    }
}

#[test]
fn shipped_official_plugin_manifests_are_admitted_without_plugin_crate_dependencies() {
    macro_rules! official {
        ($($id:literal),+ $(,)?) => {
            $(
                let input = include_str!(concat!("../../../plugins/", $id, "/noko-plugin.toml"));
                let manifest = PluginManifest::parse(input).unwrap_or_else(|error| panic!("{}: {error}", $id));
                assert_eq!(manifest.id().as_str(), $id);
                assert_eq!(manifest.platforms().unwrap().len(), 4);
            )+
        };
    }
    official!(
        "anydoc",
        "gmail",
        "google-analytics",
        "google-calendar",
        "google-document-ocr",
        "google-documents",
        "google-marketing",
        "google-service",
        "instagram",
        "meta-marketing",
        "notion",
        "resend",
        "s3",
        "thread",
        "tiktok-business",
        "web",
        "webhooky",
        "wrike",
        "x",
        "youtube",
    );
}

#[test]
fn commands_validate_and_round_trip() {
    let manifest = parse_fields("[[commands]]\nname = 'reader-1'\nexecutable = 'bin/reader'\nargs = ['fixed']\ndescription = 'Reader'\nhost_scopes = ['kv:read']\ntimeout_seconds = 3600\n").unwrap();
    assert!(manifest.supports_commands());
    let command = &manifest.commands()[0];
    assert_eq!(command.name, "reader-1");
    assert_eq!(command.executable.as_str(), "bin/reader");
    assert_eq!(command.args, ["fixed"]);
    assert_eq!(command.description.as_deref(), Some("Reader"));
    assert_eq!(command.host_scopes, ["kv:read"]);
    assert_eq!(command.timeout_seconds, Some(3600));
    assert_eq!(
        PluginManifest::parse(&toml::to_string(&manifest).unwrap()).unwrap(),
        manifest
    );
    assert!(!parse_fields("").unwrap().supports_commands());
    assert!(
        parse_fields("[[commands]]\nname='a'\nexecutable='noko-a'\ntimeout_seconds=1\n").is_ok()
    );
}

#[test]
fn commands_reject_invalid_names_paths_timeouts_and_duplicates() {
    for name in [
        "",
        "-start",
        "Upper",
        "with_underscore",
        "apple",
        "applepie",
        "kaiba-x",
        "monja",
        "noko",
        "all",
        "local",
        &"a".repeat(64),
    ] {
        assert!(
            parse_fields(&format!(
                "[[commands]]\nname='{name}'\nexecutable='bin/run'\n"
            ))
            .is_err(),
            "accepted {name:?}"
        );
    }
    for name in ["a", "x2-valid", "noko-reader", &"a".repeat(63)] {
        assert!(
            parse_fields(&format!(
                "[[commands]]\nname='{name}'\nexecutable='bin/run'\n"
            ))
            .is_ok(),
            "rejected {name:?}"
        );
    }
    for executable in [
        "",
        "/bin/run",
        "../run",
        "bin/../run",
        "bin/foo..bar",
        "bin//run",
        "bin/./run",
        "bin/run\nnext",
        "bin/run\0",
    ] {
        let encoded = toml::Value::String(executable.to_owned()).to_string();
        assert!(
            parse_fields(&format!("[[commands]]\nname='run'\nexecutable={encoded}\n")).is_err(),
            "accepted {executable:?}"
        );
    }
    for timeout in [0, 3601] {
        assert!(
            parse_fields(&format!(
                "[[commands]]\nname='run'\nexecutable='bin/run'\ntimeout_seconds={timeout}\n"
            ))
            .is_err()
        );
    }
    assert_eq!(parse_fields("[[commands]]\nname='run'\nexecutable='bin/run'\n[[commands]]\nname='run'\nexecutable='bin/other'\n").unwrap_err(), ManifestError::Duplicate { field: "commands.name" });
}

#[test]
fn command_flags_descriptions_and_denials_are_validated() {
    use noko_plugin::manifest::command_allowed;
    let base = "[[commands]]\nname='reader'\nexecutable='bin/run'\n";
    let manifest = parse_fields(&format!(
        "{base}[[commands.flags]]\nname='timeout-ms'\ntakes_value=true\n"
    ))
    .unwrap();
    let command = &manifest.commands()[0];
    let denied = vec!["reader digest".to_owned()];
    assert!(!command_allowed(
        command,
        &["--timeout-ms".into(), "5000".into(), "digest".into()],
        &denied
    ));
    assert!(command_allowed(
        command,
        &["--timeout-ms=5000".into(), "list".into()],
        &denied
    ));
    assert!(command_allowed(
        command,
        &["list".into(), "--other".into()],
        &denied
    ));
    assert!(!command_allowed(
        command,
        &["digest".into(), "--other".into()],
        &denied
    ));
    assert!(!command_allowed(
        command,
        &["--unknown".into(), "digest".into()],
        &denied
    ));
    assert!(!command_allowed(
        &parse_fields(base).unwrap().commands()[0],
        &["list".into()],
        &denied
    ));
    assert_eq!(
        parse_fields(&format!(
            "{base}description={}\n",
            toml::Value::String("a".repeat(513))
        ))
        .unwrap_err(),
        ManifestError::InvalidField {
            field: "commands.description"
        }
    );
    assert_eq!(
        parse_fields(&format!("{base}description=\"bad\\ntext\"\n")).unwrap_err(),
        ManifestError::InvalidField {
            field: "commands.description"
        }
    );
    assert_eq!(parse_fields(&format!("{base}[[commands.flags]]\nname='x'\ntakes_value=false\n[[commands.flags]]\nname='x'\ntakes_value=true\n")).unwrap_err(), ManifestError::Duplicate { field: "commands.flags.name" });
    assert_eq!(
        parse_fields(&format!(
            "{base}[[commands.flags]]\nname='Bad'\ntakes_value=false\n"
        ))
        .unwrap_err(),
        ManifestError::InvalidField {
            field: "commands.flags.name"
        }
    );
}

#[test]
fn explicit_empty_flags_allow_exact_path_denials_but_absent_flags_fail_closed() {
    use noko_plugin::manifest::command_allowed;
    let base = "[[commands]]\nname='reader'\nexecutable='bin/run'\n";
    let denied = vec!["reader digest".to_owned()];
    for declaration in ["flags = []\n", "[[commands.flags]]\n"] {
        let manifest = parse_fields(&format!("{base}{declaration}")).unwrap();
        let encoded = toml::to_string(&manifest).unwrap();
        assert_eq!(PluginManifest::parse(&encoded).unwrap(), manifest);
        let command = &manifest.commands()[0];
        assert!(!command_allowed(command, &["digest".into()], &denied));
        assert!(command_allowed(command, &["list".into()], &denied));
        assert!(!command_allowed(
            command,
            &["--unknown".into(), "list".into()],
            &denied
        ));
    }
    let manifest = parse_fields(base).unwrap();
    assert!(!command_allowed(
        &manifest.commands()[0],
        &["list".into()],
        &denied
    ));
    assert!(
        parse_fields(&format!(
            "{base}[[commands.flags]]\n[[commands.flags]]\nname='x'\ntakes_value=false\n"
        ))
        .is_err()
    );
}

#[test]
fn event_stream_grants_round_trip_and_defaults_are_omitted() {
    use noko_plugin::manifest::{EventMode, NetworkGrant, STREAM_EVENT};

    let fields = "[[events]]\nname='relay'\non=['source.stream']\nexecutable='bin/relay'\nmode='stream'\nnetwork='egress'\nenv=['UPSTREAM_PORT', 'SECRET_X']\ntimeout_seconds=86400\n";
    let manifest = parse_fields(fields).unwrap();
    let hook = &manifest.events()[0];
    assert_eq!(hook.mode, EventMode::Stream);
    assert_eq!(hook.network, NetworkGrant::Egress);
    assert_eq!(hook.on, [STREAM_EVENT]);
    assert_eq!(hook.env, ["UPSTREAM_PORT", "SECRET_X"]);
    assert_eq!(hook.effective_timeout_seconds(), 86400);
    let encoded = toml::to_string(&manifest).unwrap();
    assert_eq!(PluginManifest::parse(&encoded).unwrap(), manifest);

    let default =
        parse_fields("[[events]]\nname='run'\non=['session.completed']\nexecutable='bin/run'\n")
            .unwrap();
    assert_eq!(default.events()[0].effective_timeout_seconds(), 120);
    assert_eq!(default.events()[0].network, NetworkGrant::None);
    let explicit_none = parse_fields(
        "[[events]]\nname='run'\non=['session.completed']\nexecutable='bin/run'\nnetwork='none'\n",
    )
    .unwrap();
    assert_eq!(explicit_none.events()[0].network, NetworkGrant::None);
    let encoded = toml::to_string(&default).unwrap();
    let value: toml::Value = encoded.parse().unwrap();
    let event = &value["events"][0];
    assert!(event.get("mode").is_none());
    assert!(event.get("network").is_none());
    assert!(event.get("env").is_none());

    let stream = parse_fields(
        "[[events]]\nname='relay'\non=['source.stream']\nexecutable='bin/relay'\nmode='stream'\n",
    )
    .unwrap();
    assert_eq!(stream.events()[0].effective_timeout_seconds(), 3600);
}

#[test]
fn event_grants_reject_invalid_names_modes_and_timeouts() {
    let base =
        "[[events]]\nname='relay'\non=['source.stream']\nexecutable='bin/relay'\nmode='stream'\n";
    for env in [
        "['PATH']".to_owned(),
        "['NOKO_PLUGIN_X']".to_owned(),
        "['LD_PRELOAD']".to_owned(),
        "['lowercase']".to_owned(),
        "['SECRET_X', 'SECRET_X']".to_owned(),
        format!(
            "[{}]",
            (0..33)
                .map(|i| format!("'KEY_{i}'"))
                .collect::<Vec<_>>()
                .join(", ")
        ),
    ] {
        let expected = if env == "['SECRET_X', 'SECRET_X']" {
            ManifestError::Duplicate {
                field: "events.env",
            }
        } else {
            ManifestError::InvalidField {
                field: "events.env",
            }
        };
        assert_eq!(
            parse_fields(&format!("{base}env={env}\n")),
            Err(expected),
            "{env}"
        );
    }
    for fields in [
        "[[events]]\nname='run'\non=['session.completed']\nexecutable='bin/run'\nmode='stream'\n",
        "[[events]]\nname='run'\non=['source.stream', 'session.completed']\nexecutable='bin/run'\nmode='stream'\n",
        "[[events]]\nname='run'\non=['source.stream']\nexecutable='bin/run'\nmode='oneshot'\n",
        "[[events]]\nname='run'\non=['source.stream']\nexecutable='bin/run'\nmode='stream'\ntimeout_seconds=86401\n",
    ] {
        let field = if fields.contains("timeout_seconds") {
            "events.timeout_seconds"
        } else {
            "events.on"
        };
        assert_eq!(
            parse_fields(fields),
            Err(ManifestError::InvalidField { field }),
            "{fields}"
        );
    }
    for (mode, event, limit) in [
        ("oneshot", "session.completed", 3600),
        ("stream", "source.stream", 86400),
    ] {
        let fields = format!(
            "[[events]]\nname='run'\non=['{event}']\nexecutable='bin/run'\nmode='{mode}'\ntimeout_seconds="
        );
        assert!(parse_fields(&format!("{fields}{limit}\n")).is_ok());
        assert_eq!(
            parse_fields(&format!("{fields}{}\n", limit + 1)),
            Err(ManifestError::InvalidField {
                field: "events.timeout_seconds"
            })
        );
    }
}

#[test]
fn sandbox_and_manifest_environment_grants_conform_on_common_names() {
    let base =
        "[[events]]\nname='relay'\non=['source.stream']\nexecutable='bin/relay'\nmode='stream'\n";
    for name in [
        "SECRET_X",
        "UPSTREAM_PORT",
        "PATH",
        "HOME",
        "TMPDIR",
        "LD_PRELOAD",
        "DYLD_X",
        "NOKO_PLUGIN_X",
    ] {
        let manifest_accepts = parse_fields(&format!("{base}env=['{name}']\n")).is_ok();
        assert_eq!(
            manifest_accepts,
            noko_sandbox::granted_environment_name_allowed(name),
            "{name}"
        );
    }
}

#[test]
fn webhooky_relay_manifest_has_stream_grants() {
    use noko_plugin::manifest::{EventMode, NetworkGrant};

    let manifest =
        PluginManifest::parse(include_str!("../../../plugins/webhooky/noko-plugin.toml")).unwrap();
    let relay = manifest
        .events()
        .iter()
        .find(|event| event.name == "relay")
        .unwrap();
    assert_eq!(relay.on, ["source.stream"]);
    assert_eq!(relay.executable.as_str(), "noko-webhooky");
    assert_eq!(relay.args, ["stream"]);
    assert_eq!(relay.mode, EventMode::Stream);
    assert_eq!(relay.network, NetworkGrant::Egress);
    assert_eq!(
        relay.env,
        [
            "WEBHOOKY_BASE_URL",
            "WEBHOOKY_API_KEY",
            "WEBHOOKY_API_SECRET"
        ]
    );
    assert_eq!(relay.timeout_seconds, Some(3600));
}
