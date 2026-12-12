#![forbid(unsafe_code)]

use super::*;
use crate::{NativeBindError, bind_native_node};
use noko_sandbox::{ContainerInventory, ContainerRuntime, DefaultContainerOverrides};
use std::{os::unix::fs::PermissionsExt, path::Path};

pub(super) fn setup(f: &Fixture) -> (NativeHostConfig, ContainerInventory) {
    let mut config = adapter(
        f,
        Arc::new(Mock {
            proof: ShutdownProof::NeverStarted,
        }),
    )
    .config;
    config.policy.backend = SandboxBackend::Container;
    fs::set_permissions(&config.host.app_root, fs::Permissions::from_mode(0o700)).unwrap();
    let registry = config.host.app_root.join("containers.toml");
    fs::write(&registry, "default='one'\n[profiles.one]\nruntime='docker'\nimage='fixture:one'\nrunnerPath='/opt/fixture/docker'\n[profiles.two]\nruntime='docker'\nimage='fixture:two'\nrunnerPath='/opt/fixture/docker'\n").unwrap();
    fs::set_permissions(registry, fs::Permissions::from_mode(0o600)).unwrap();
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::Docker,
            "/opt/fixture/docker".into(),
            ["fixture:one".into(), "fixture:two".into()],
        )
        .unwrap();
    (config, inventory)
}

#[test]
fn binds_default_concrete_and_trusted_override_per_node() {
    for (declaration, expected, override_default) in [
        (json!({"command":["/bin/cat"]}), "fixture:one", false),
        (
            json!({"runtime":"default","command":["/bin/cat"]}),
            "fixture:two",
            true,
        ),
        (
            json!({"profile":"one","command":["/bin/cat"]}),
            "fixture:one",
            true,
        ),
        (
            json!({"runtime":"docker","image":"fixture:two","runnerPath":"/opt/fixture/docker","command":["/bin/cat"]}),
            "fixture:two",
            false,
        ),
    ] {
        let f = Fixture::new();
        let (config, inventory) = setup(&f);
        let mut env = DefaultContainerOverrides::default();
        if override_default {
            env.profile = Some("two".into());
        }
        let result = bind_native_node(
            &json!({"nodeType":"container", "container":declaration}),
            config,
            &env,
            &inventory,
        )
        .unwrap();
        let selected = result.config.container.as_ref().unwrap();
        assert_eq!(selected.image(), expected);
        assert_eq!(selected.runtime(), ContainerRuntime::Docker);
        assert_eq!(selected.runner_path(), Path::new("/opt/fixture/docker"));
        assert_eq!((result.config.command)().path, PathBuf::from("/bin/cat"));
    }
}

#[test]
fn command_sandbox_and_failures_are_closed_before_command_factory() {
    let f = Fixture::new();
    let (mut config, inventory) = setup(&f);
    let calls = Arc::new(AtomicUsize::new(0));
    let counted = calls.clone();
    config.command = Arc::new(move || {
        counted.fetch_add(1, Ordering::SeqCst);
        CommandSpec::new("/bin/cat")
    });
    let result = bind_native_node(&json!({"nodeType":"command", "command":{"executable":"/bin/cat"}, "sandbox":{"backend":"container"}}), config, &DefaultContainerOverrides::default(), &inventory).unwrap();
    assert_eq!(
        result.config.container.as_ref().unwrap().image(),
        "fixture:one"
    );
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    for payload in [
        json!({"nodeType":"container","container":{"profile":"missing","command":["/bin/cat"]}}),
        json!({"nodeType":"container","container":{"image":"fixture:one","command":["/bin/cat"]}}),
        json!({"nodeType":"container","container":{"runtime":"docker","build":{"contextPath":"fixture"},"command":["/bin/cat"]}}),
        json!({"nodeType":"command","command":{"executable":"/bin/cat"},"sandbox":{"backend":"container","networkPolicy":"egress-allowed"}}),
    ] {
        let f = Fixture::new();
        let (mut config, inventory) = setup(&f);
        let calls = Arc::new(AtomicUsize::new(0));
        let counted = calls.clone();
        config.command = Arc::new(move || {
            counted.fetch_add(1, Ordering::SeqCst);
            CommandSpec::new("/bin/cat")
        });
        assert!(
            bind_native_node(
                &payload,
                config,
                &DefaultContainerOverrides::default(),
                &inventory
            )
            .is_err()
        );
        assert_eq!(calls.load(Ordering::SeqCst), 0);
    }
}

#[test]
fn noncontainer_policy_and_missing_default_fail_closed() {
    let f = Fixture::new();
    let (mut config, inventory) = setup(&f);
    config.policy.backend = SandboxBackend::Seatbelt;
    config
        .policy
        .environment
        .insert("MODE".into(), "trusted".into());
    let node = json!({"nodeType":"command", "timeoutMs":1000, "command":{"executable":"/bin/cat","environment":{"MODE":"trusted"}}, "sandbox":{"backend":"seatbelt"}});
    let bound = bind_native_node(
        &node,
        config,
        &DefaultContainerOverrides::default(),
        &inventory,
    )
    .unwrap();
    assert!(bound.config.container.is_none());
    assert_eq!(bound.config.timeout, Duration::from_secs(1));

    let f = Fixture::new();
    let (config, inventory) = setup(&f);
    fs::remove_file(config.host.app_root.join("containers.toml")).unwrap();
    assert!(
        bind_native_node(
            &json!({"nodeType":"container","container":{"command":["/bin/cat"]}}),
            config,
            &DefaultContainerOverrides::default(),
            &inventory
        )
        .is_err()
    );

    let f = Fixture::new();
    let (mut config, inventory) = setup(&f);
    config
        .policy
        .environment
        .insert("MODE".into(), "trusted".into());
    assert!(bind_native_node(&json!({"nodeType":"container","container":{"command":["/bin/cat"],"environment":{"MODE":"different"}}}), config, &DefaultContainerOverrides::default(), &inventory).is_err());
}

#[test]
fn explicit_container_defaults_inherit_the_outer_network_ceiling() {
    for (container, requested, allowed, expected) in [
        (
            json!("default"),
            None,
            NetworkPolicy::Denied,
            Some(NetworkPolicy::Denied),
        ),
        (
            json!({"runtime":"default"}),
            None,
            NetworkPolicy::EgressAllowed,
            Some(NetworkPolicy::Denied),
        ),
        (
            json!({"runtime":"default"}),
            Some("egress-allowed"),
            NetworkPolicy::EgressAllowed,
            Some(NetworkPolicy::EgressAllowed),
        ),
        (
            json!({"runtime":"default","networkPolicy":"denied"}),
            Some("egress-allowed"),
            NetworkPolicy::EgressAllowed,
            Some(NetworkPolicy::Denied),
        ),
        (
            json!({"runtime":"default","networkPolicy":"egress-allowed"}),
            Some("denied"),
            NetworkPolicy::EgressAllowed,
            None,
        ),
        (
            json!({"runtime":"default"}),
            Some("egress-allowed"),
            NetworkPolicy::Denied,
            None,
        ),
    ] {
        let f = Fixture::new();
        let (mut config, inventory) = setup(&f);
        config.policy.network = allowed;
        let mut payload = json!({
            "nodeType": "command",
            "command": {"executable": "/bin/cat"},
            "sandbox": {"backend": "container", "container": container},
        });
        if let Some(requested) = requested {
            payload["sandbox"]["networkPolicy"] = json!(requested);
        }
        let bound = bind_native_node(
            &payload,
            config,
            &DefaultContainerOverrides::default(),
            &inventory,
        );
        if let Some(expected) = expected {
            let bound = bound.unwrap();
            assert_eq!(bound.config.policy.network, expected);
            assert_eq!(
                bound.config.container.as_ref().unwrap().image(),
                "fixture:one"
            );
        } else {
            assert!(bound.is_err());
        }
    }
}

#[test]
fn host_termination_is_retained_and_unsupported_controls_are_rejected() {
    use noko_procrun::TerminationProfile;

    let node = json!({"nodeType":"container","container":{"command":["/bin/cat"]}});
    let f = Fixture::new();
    let (mut config, inventory) = setup(&f);
    config.command = Arc::new(|| {
        let mut spec = CommandSpec::new("/bin/cat");
        spec.termination = TerminationProfile::KillGroupAlways;
        spec
    });
    let bound = bind_native_node(
        &node,
        config,
        &DefaultContainerOverrides::default(),
        &inventory,
    )
    .unwrap();
    for _ in 0..2 {
        let command = (bound.config.command)();
        assert_eq!(command.termination, TerminationProfile::KillGroupAlways);
        assert!(!command.inherit_env);
    }

    let unsupported: [fn(&mut CommandSpec); 5] = [
        |spec| spec.output_limit = Some(123),
        |spec| spec.deadline = Some(SystemTime::now().into()),
        |spec| spec.stdin = Some(Vec::new()),
        |spec| spec.env.push(("UNADMITTED".into(), "fixture".into())),
        |spec| {
            spec.extra_files
                .push(fs::File::open("/dev/null").unwrap().into())
        },
    ];
    for set_option in unsupported {
        let f = Fixture::new();
        let (mut config, inventory) = setup(&f);
        config.command = Arc::new(move || {
            let mut spec = CommandSpec::new("/bin/cat");
            set_option(&mut spec);
            spec
        });
        assert!(
            bind_native_node(
                &node,
                config,
                &DefaultContainerOverrides::default(),
                &inventory
            )
            .is_err()
        );
    }
}

#[test]
fn read_only_paths_must_be_disjoint_from_explicit_and_implicit_writes() {
    for (read_relative, write_relative, accepted) in [
        ("data/readonly", "data", false),
        ("data", "data/writable", false),
        ("data", "data", false),
        ("work/readonly", "data", false),
        ("state/readonly", "data", false),
        ("readonly", "data", true),
    ] {
        let f = Fixture::new();
        let (mut config, inventory) = setup(&f);
        let read_path = f.0.join(read_relative);
        let write_path = f.0.join(write_relative);
        fs::create_dir_all(&read_path).unwrap();
        fs::create_dir_all(&write_path).unwrap();
        config.policy.read_paths.push(read_path.clone());
        config.policy.write_paths.push(write_path);
        let node = json!({
            "nodeType": "command",
            "command": {"executable": "/bin/cat"},
            "sandbox": {"backend":"container","readPaths":[read_path]},
        });
        let bound = bind_native_node(
            &node,
            config,
            &DefaultContainerOverrides::default(),
            &inventory,
        );
        if accepted {
            assert!(bound.is_ok());
        } else {
            assert_eq!(
                bound.err(),
                Some(NativeBindError::Invalid(
                    "sandbox read-only and writable paths overlap".into()
                ))
            );
        }
    }
}

#[tokio::test]
async fn read_only_rejects_container_and_plugin_ipc_before_launch() {
    for (backend, ipc) in [
        (SandboxBackend::Container, SandboxIpcProfile::GeneralCommand),
        (SandboxBackend::Seatbelt, SandboxIpcProfile::PluginIpc),
    ] {
        let fixture = Fixture::new();
        let mut native = adapter(
            &fixture,
            Arc::new(Mock {
                proof: ShutdownProof::NeverStarted,
            }),
        );
        native.config.policy.backend = backend;
        native.config.policy.ipc = ipc;
        let mut input = payload("");
        input.tool_policy.preset = ToolPolicyPreset::ReadOnly;
        assert!(native.execute_monitored(&input, &ctx()).await.is_err());
        assert!(!native.config.lifecycle.is_fenced());
    }
}

#[test]
fn apple_container_is_rejected_at_binding_for_both_node_forms() {
    for node in [
        json!({"nodeType":"container", "container":{"profile":"apple", "command":["/bin/cat"]}}),
        json!({"nodeType":"command", "command":{"executable":"/bin/cat"}, "sandbox":{"backend":"container", "container":{"profile":"apple"}}}),
    ] {
        let fixture = Fixture::new();
        let (config, mut inventory) = setup(&fixture);
        let registry = config.host.app_root.join("containers.toml");
        fs::write(&registry, "[profiles.apple]\nruntime='apple-container'\nimage='fixture:apple'\nrunnerPath='/fixture/apple'\n").unwrap();
        inventory
            .register(
                ContainerRuntime::AppleContainer,
                "/fixture/apple".into(),
                ["fixture:apple".into()],
            )
            .unwrap();
        let error = match bind_native_node(
            &node,
            config,
            &DefaultContainerOverrides::default(),
            &inventory,
        ) {
            Ok(_) => panic!("Apple Container must be rejected"),
            Err(error) => error,
        };
        assert_eq!(error, NativeBindError::AppleContainerUnsupported);
    }
}

#[test]
fn a_container_node_type_with_sandbox_container_names_the_conflicting_selectors() {
    let f = Fixture::new();
    let (config, inventory) = setup(&f);
    let node = json!({
        "nodeType":"container",
        "container":{"command":["/bin/cat"]},
        "sandbox":{"backend":"container","container":{"profile":"one"}}
    });
    assert_eq!(
        bind_native_node(
            &node,
            config,
            &DefaultContainerOverrides::default(),
            &inventory
        )
        .err(),
        Some(NativeBindError::ConflictingContainerSelectors)
    );
}

#[test]
fn a_templated_container_executable_is_rejected_whether_absolute_or_not() {
    for program in ["/bin/{{input.name}}", "{{input.name}}"] {
        let f = Fixture::new();
        let (mut config, inventory) = setup(&f);
        config.command = Arc::new(move || CommandSpec::new(program));
        let node = json!({"nodeType":"container","container":{"command":[program]}});
        assert_eq!(
            bind_native_node(
                &node,
                config,
                &DefaultContainerOverrides::default(),
                &inventory
            )
            .err(),
            Some(NativeBindError::Invalid(
                "the container executable cannot be a template".into()
            ))
        );
    }
}
