#![forbid(unsafe_code)]

use std::path::Path;

use noko_sandbox::{
    ContainerError, ContainerInventory, ContainerRegistry, ContainerRuntime,
    DefaultContainerOverrides, ResolvedContainer, WorkflowContainer, WorkflowContainerError,
};
use noko_workflow::{
    instance::sandbox::{Runtime, Sandbox},
    model::execution::decode_container,
};
use serde_json::{Value, json};

const PODMAN: &str = "/opt/fixture/podman";
const MAC: &str = "/opt/fixture/container";
const DOCKER: &str = "/opt/fixture/docker";
const IMAGE: &str = "fixture/node:v1";
const ALTERNATE: &str = "fixture/node:v2";

fn app() -> (ContainerRegistry, ContainerInventory) {
    let registry = ContainerRegistry::parse_toml(
        r#"
default = "daily"

[profiles.daily]
runtime = "podman"
image = "fixture/node:v1"
runnerPath = "/opt/fixture/podman"

[profiles.mac]
runtime = "apple-container"
image = "fixture/node:v1"
"#,
    )
    .unwrap();
    let mut inventory = ContainerInventory::default();
    for (runtime, runner) in [
        (ContainerRuntime::AppleContainer, MAC),
        (ContainerRuntime::Docker, DOCKER),
        (ContainerRuntime::Podman, PODMAN),
    ] {
        inventory
            .register(runtime, runner.into(), [IMAGE.into(), ALTERNATE.into()])
            .unwrap();
    }
    (registry, inventory)
}

fn sandbox(value: Value) -> Sandbox {
    serde_json::from_value(value).unwrap()
}

fn assert_target(
    resolved: WorkflowContainer<'_>,
    runtime: ContainerRuntime,
    runner: &str,
    image: &str,
) {
    let WorkflowContainer::Resolved(resolved) = resolved else {
        panic!("expected an admitted registry selection");
    };
    let resolved: ResolvedContainer = resolved;
    assert_eq!(resolved.runtime(), runtime);
    assert_eq!(resolved.runner_path(), Path::new(runner));
    assert_eq!(resolved.image(), image);
}

#[test]
fn selectorless_container_backend_and_default_forms_resolve_the_host_default() {
    let (registry, inventory) = app();
    let env = DefaultContainerOverrides::default();
    for declaration in [
        json!({"backend":"container"}),
        json!({"backend":"container","container":{}}),
        json!({"backend":"container","container":{"networkPolicy":"denied","mounts":[
            {"source":"/fixture/assets","target":"/assets"}
        ]}}),
        json!({"backend":"container","container":"default"}),
        json!({"backend":"container","container":{"runtime":"default"}}),
    ] {
        let sandbox = sandbox(declaration);
        let selected = registry
            .resolve_workflow_sandbox(&sandbox, &env, &inventory)
            .unwrap()
            .unwrap();
        assert_target(selected, ContainerRuntime::Podman, PODMAN, IMAGE);
    }
    let env = DefaultContainerOverrides {
        runtime: Some("docker".into()),
        image: Some(ALTERNATE.into()),
        ..Default::default()
    };
    for declaration in [
        json!("default"),
        json!({"runtime":"default"}),
        json!({"command":["fixture-node"]}),
    ] {
        let execution = decode_container(declaration).unwrap();
        let selected = registry
            .resolve_workflow_execution(&execution, &env, &inventory)
            .unwrap();
        assert_target(selected, ContainerRuntime::Docker, DOCKER, ALTERNATE);
    }
}

#[test]
fn explicit_runtime_and_named_profile_preserve_overrides_without_default_env() {
    let (registry, inventory) = app();
    let env = DefaultContainerOverrides {
        runtime: Some("invalid".into()),
        ..Default::default()
    };
    let sandbox = sandbox(json!({
        "backend":"container",
        "container":{"runtime":"docker","image":ALTERNATE,"runnerPath":DOCKER}
    }));
    assert_target(
        registry
            .resolve_workflow_sandbox(&sandbox, &env, &inventory)
            .unwrap()
            .unwrap(),
        ContainerRuntime::Docker,
        DOCKER,
        ALTERNATE,
    );
    let execution = decode_container(json!({
        "profile":"mac","image":ALTERNATE,"runnerPath":MAC
    }))
    .unwrap();
    assert_target(
        registry
            .resolve_workflow_execution(&execution, &env, &inventory)
            .unwrap(),
        ContainerRuntime::AppleContainer,
        MAC,
        ALTERNATE,
    );
}

#[test]
fn explicit_runtime_without_image_uses_same_inventory_policy_in_both_workflow_forms() {
    let (registry, ambiguous) = app();
    let mut unique = ContainerInventory::default();
    let env = DefaultContainerOverrides::default();
    for (runtime_name, runtime, runner) in [
        ("apple-container", ContainerRuntime::AppleContainer, MAC),
        ("docker", ContainerRuntime::Docker, DOCKER),
        ("podman", ContainerRuntime::Podman, PODMAN),
    ] {
        unique
            .register(runtime, runner.into(), [ALTERNATE.into()])
            .unwrap();
        let input = json!({"runtime": runtime_name});
        let sandbox = sandbox(json!({"backend":"container", "container":input.clone()}));
        let execution = decode_container(input).unwrap();
        assert_target(
            registry
                .resolve_workflow_sandbox(&sandbox, &env, &unique)
                .unwrap()
                .unwrap(),
            runtime,
            runner,
            ALTERNATE,
        );
        assert_target(
            registry
                .resolve_workflow_execution(&execution, &env, &unique)
                .unwrap(),
            runtime,
            runner,
            ALTERNATE,
        );
        for result in [
            registry.resolve_workflow_sandbox(&sandbox, &env, &ambiguous),
            registry
                .resolve_workflow_execution(&execution, &env, &ambiguous)
                .map(Some),
        ] {
            assert!(matches!(
                result,
                Err(WorkflowContainerError::Selection(
                    ContainerError::ImageAmbiguous
                ))
            ));
        }
    }
}

#[test]
fn only_noncontainer_can_return_none() {
    let (registry, inventory) = app();
    let env = DefaultContainerOverrides::default();
    let seatbelt = sandbox(json!({"backend":"seatbelt"}));
    assert!(
        registry
            .resolve_workflow_sandbox(&seatbelt, &env, &inventory)
            .unwrap()
            .is_none()
    );
    let illegal = sandbox(json!({"backend":"seatbelt","container":"default"}));
    assert!(matches!(
        registry.resolve_workflow_sandbox(&illegal, &env, &inventory),
        Err(WorkflowContainerError::InvalidDeclaration(_))
    ));
    let plain = ContainerRegistry::default();
    let default = sandbox(json!({"backend":"container"}));
    assert!(matches!(
        plain.resolve_workflow_sandbox(&default, &env, &inventory),
        Err(WorkflowContainerError::Selection(
            ContainerError::DefaultUnavailable
        ))
    ));
    let missing_runtime = decode_container(json!({"command":["fixture-node"]})).unwrap();
    assert!(matches!(
        registry.resolve_workflow_execution(&missing_runtime, &env, &ContainerInventory::default()),
        Err(WorkflowContainerError::Selection(
            ContainerError::RuntimeUnavailable
        ))
    ));
    let missing_profile = decode_container(json!({"profile":"unknown"})).unwrap();
    assert!(matches!(
        registry.resolve_workflow_execution(&missing_profile, &env, &inventory),
        Err(WorkflowContainerError::Selection(
            ContainerError::ProfileUnavailable
        ))
    ));
    let missing_image =
        decode_container(json!({"runtime":"docker","image":"fixture/absent"})).unwrap();
    assert!(matches!(
        registry.resolve_workflow_execution(&missing_image, &env, &inventory),
        Err(WorkflowContainerError::Selection(
            ContainerError::ImageUnavailable
        ))
    ));
}

#[test]
fn legacy_runtime_auto_and_runner_kind_remain_distinct_container_decisions() {
    let (registry, inventory) = app();
    let env = DefaultContainerOverrides::default();
    for (declaration, expected_runner) in [
        (json!({"runtime":"auto"}), None),
        (json!({"runnerPath":PODMAN}), Some(PODMAN)),
    ] {
        let sandbox = sandbox(json!({"backend":"container","container":declaration}));
        assert!(matches!(
            registry.resolve_workflow_sandbox(&sandbox, &env, &inventory),
            Ok(Some(WorkflowContainer::LegacyAuto {
                image: Some("riela-builtin-addons:local"),
                runner_path
            })) if runner_path == expected_runner
        ));
    }
    let explicit_auto = decode_container(json!({
        "runtime":"auto","image":IMAGE,"runnerPath":DOCKER
    }))
    .unwrap();
    assert!(matches!(
        registry.resolve_workflow_execution(&explicit_auto, &env, &inventory),
        Ok(WorkflowContainer::LegacyAuto {
            image: Some(IMAGE),
            runner_path: Some(DOCKER)
        })
    ));
    let legacy = decode_container(json!({
        "build":{"contextPath":"fixture-build"},"runnerKind":"podman","runnerPath":PODMAN,
        "command":["fixture-node"]
    }))
    .unwrap();
    let original = registry
        .resolve_workflow_execution(&legacy, &env, &inventory)
        .unwrap();
    assert_eq!(original, WorkflowContainer::LegacyExecution(&legacy));
    assert_eq!(legacy.image.as_deref(), Some("fixture-build"));
    assert_eq!(legacy.runner_kind.as_deref(), Some("podman"));
    assert_eq!(legacy.runner_path.as_deref(), Some(PODMAN));
}

#[test]
fn manually_constructed_conflicting_selectors_do_not_reach_registry() {
    let (registry, inventory) = app();
    let env = DefaultContainerOverrides::default();
    let mut direct = decode_container(json!("default")).unwrap();
    direct.runner_kind = Some("docker".to_owned());
    assert!(matches!(
        registry.resolve_workflow_execution(&direct, &env, &inventory),
        Err(WorkflowContainerError::InvalidDeclaration(_))
    ));
    direct.runner_kind = None;
    direct.image = Some(IMAGE.to_owned());
    assert!(matches!(
        registry.resolve_workflow_execution(&direct, &env, &inventory),
        Err(WorkflowContainerError::InvalidDeclaration(_))
    ));
    direct.runtime = Some(Runtime::Docker);
    direct.profile = Some("mac".to_owned());
    assert!(matches!(
        registry.resolve_workflow_execution(&direct, &env, &inventory),
        Err(WorkflowContainerError::InvalidDeclaration(_))
    ));
}
