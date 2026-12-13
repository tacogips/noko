use std::{
    collections::BTreeSet,
    process::{Command, Output},
};

use noko::cli::{inventory::cli_inventory, superseded::SUPERSEDED, toplevel::TopLevel};
use noko_graphql::RootKind;

const EXTENSIONS: &[&str] = &[
    "send",
    "research",
    "topic",
    "drone",
    "mesh",
    "board",
    "knowledge",
    "search",
];

fn run(args: &[&str]) -> Output {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", &root)
        .current_dir(&root)
        .args(args)
        .output()
        .expect("run noko")
}

#[test]
fn extension_inventory_bijection_41() {
    let output = run(&["--help"]);
    assert!(output.status.success());
    let help = String::from_utf8(output.stdout).unwrap();
    let listed: BTreeSet<_> = help
        .split_once("Commands:\n")
        .unwrap()
        .1
        .lines()
        .filter_map(|line| line.split_whitespace().next())
        .collect();
    let tops: BTreeSet<_> = TopLevel::ALL.into_iter().map(TopLevel::name).collect();
    let paths: BTreeSet<_> = cli_inventory()
        .into_iter()
        .map(|(path, _)| {
            let mut words = path.split_whitespace();
            assert_eq!(words.next(), Some("noko"));
            words.next().expect("catalog command")
        })
        .collect();
    assert_eq!(tops.len(), 42);
    assert_eq!(listed, tops);
    assert_eq!(paths, tops);
}

#[test]
fn no_handler_reports_not_wired_extension() {
    let paths: Vec<_> = cli_inventory()
        .into_iter()
        .filter(|(path, _)| {
            path.split_whitespace()
                .nth(1)
                .is_some_and(|name| EXTENSIONS.contains(&name))
        })
        .collect();
    assert!(!paths.is_empty());
    for (path, _) in paths {
        let mut args: Vec<_> = path.split_whitespace().skip(1).collect();
        for suffix in ["--help", "--invalid-e90-option"] {
            args.push(suffix);
            let output = run(&args);
            let text = format!(
                "{} {}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            assert!(
                !text.contains("not available in this build"),
                "{args:?}: {text}"
            );
            args.pop();
        }
    }
}

#[test]
fn superseded_still_rejected_including_send_bot() {
    for entry in SUPERSEDED {
        let output = run(entry.shape);
        assert_eq!(output.status.code(), Some(2), "{:?}", entry.shape);
    }
    for args in [
        &["send", "--bot"][..],
        &["research", "--remote"],
        &["mesh", "--remote"],
    ] {
        assert_eq!(run(args).status.code(), Some(2), "{args:?}");
    }
}

#[test]
fn no_extension_graphql_roots() {
    let output = run(&["graphql", "schema"]);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let sdl = String::from_utf8(output.stdout).unwrap();
    let mut kind = None;
    let mut actual = BTreeSet::new();
    let mut argument_depth = 0usize;
    for line in sdl.lines().map(str::trim) {
        match line {
            "type Query {" => {
                kind = Some(RootKind::Query);
                continue;
            }
            "type Mutation {" => {
                kind = Some(RootKind::Mutation);
                continue;
            }
            "}" if kind.is_some() => {
                kind = None;
                continue;
            }
            _ => {}
        }
        if let Some(root) = kind {
            if argument_depth == 0
                && !line.is_empty()
                && !line.starts_with('"')
                && !line.starts_with('#')
            {
                let name = line.split(['(', ':', ' ']).next().unwrap();
                assert!(actual.insert((root, name.to_owned())), "duplicate {name}");
            }
            argument_depth += line.matches('(').count();
            argument_depth = argument_depth.saturating_sub(line.matches(')').count());
        }
    }
    // P7-13 retained CLI/library SDL roots, pinned independently of the live inventory.
    let expected: BTreeSet<_> = [
        (RootKind::Query, "workflows".to_owned()),
        (RootKind::Query, "workflow".to_owned()),
        (RootKind::Mutation, "registerMutableWorkflow".to_owned()),
        (RootKind::Mutation, "updateMutableWorkflow".to_owned()),
        (RootKind::Mutation, "deleteMutableWorkflow".to_owned()),
        (RootKind::Mutation, "activateWorkflow".to_owned()),
        (RootKind::Mutation, "deactivateWorkflow".to_owned()),
        (RootKind::Mutation, "consolidateWorkflows".to_owned()),
        (RootKind::Query, "workflowExecution".to_owned()),
        (RootKind::Mutation, "executeWorkflow".to_owned()),
        (RootKind::Mutation, "rerunSession".to_owned()),
        (RootKind::Mutation, "resumeSession".to_owned()),
        (RootKind::Mutation, "stopSession".to_owned()),
        (RootKind::Mutation, "continueSession".to_owned()),
        (RootKind::Query, "workflowDefinitionHistory".to_owned()),
        (RootKind::Query, "workflowDefinition".to_owned()),
        (RootKind::Query, "workflowDefinitionDiff".to_owned()),
        (RootKind::Mutation, "updateWorkflowDefinition".to_owned()),
        (
            RootKind::Mutation,
            "updateWorkflowDefinitionPrompt".to_owned(),
        ),
        (RootKind::Mutation, "restoreWorkflowDefinition".to_owned()),
        (RootKind::Mutation, "undoWorkflowDefinition".to_owned()),
        (RootKind::Mutation, "redoWorkflowDefinition".to_owned()),
        (RootKind::Mutation, "importWorkflowDefinition".to_owned()),
        (RootKind::Mutation, "exportWorkflowDefinition".to_owned()),
        (RootKind::Query, "routines".to_owned()),
        (RootKind::Query, "routine".to_owned()),
        (RootKind::Mutation, "createRoutine".to_owned()),
        (RootKind::Mutation, "completeRoutine".to_owned()),
        (RootKind::Mutation, "setRoutineStatus".to_owned()),
        (RootKind::Mutation, "setRoutineOverlapPolicy".to_owned()),
        (RootKind::Mutation, "deleteRoutine".to_owned()),
        (RootKind::Query, "taskHandover".to_owned()),
        (RootKind::Query, "tasksAwaitingHandover".to_owned()),
        (RootKind::Mutation, "requestTaskHandover".to_owned()),
        (RootKind::Mutation, "answerTask".to_owned()),
        (RootKind::Mutation, "takeoverTask".to_owned()),
        (RootKind::Mutation, "heartbeatAttempt".to_owned()),
        (RootKind::Mutation, "reportAttempt".to_owned()),
        (RootKind::Query, "modelCatalog".to_owned()),
        (RootKind::Query, "providers".to_owned()),
        (RootKind::Query, "provider".to_owned()),
        (RootKind::Mutation, "refreshProviders".to_owned()),
        (RootKind::Mutation, "saveProviderInstance".to_owned()),
        (RootKind::Mutation, "removeProviderInstance".to_owned()),
        (RootKind::Query, "plugins".to_owned()),
        (RootKind::Query, "plugin".to_owned()),
        (RootKind::Mutation, "enablePlugin".to_owned()),
        (RootKind::Mutation, "disablePlugin".to_owned()),
        (RootKind::Mutation, "runPluginAction".to_owned()),
        (RootKind::Query, "managerSession".to_owned()),
        (RootKind::Mutation, "sendManagerMessage".to_owned()),
        (RootKind::Mutation, "replayCommunication".to_owned()),
        (RootKind::Mutation, "retryCommunicationDelivery".to_owned()),
        (RootKind::Query, "workflowSession".to_owned()),
        (RootKind::Query, "sessionHealth".to_owned()),
        (RootKind::Query, "sessionProgress".to_owned()),
        // P11-CAP-GQL-VIEWS: session, loop and workflow-instance views.
        (RootKind::Query, "workflowSessions".to_owned()),
        (RootKind::Query, "loopSessions".to_owned()),
        (RootKind::Query, "loopEvidence".to_owned()),
        (RootKind::Query, "loopEvidenceDiff".to_owned()),
        (RootKind::Query, "loopWorkflowStats".to_owned()),
        (RootKind::Query, "workflowInstances".to_owned()),
        (RootKind::Query, "workflowInstance".to_owned()),
        (RootKind::Mutation, "createWorkflowInstance".to_owned()),
        (RootKind::Mutation, "updateWorkflowInstance".to_owned()),
        (RootKind::Mutation, "deleteWorkflowInstance".to_owned()),
    ]
    .into_iter()
    .collect();
    assert_eq!(actual, expected);
}

#[test]
fn lean_vector_tests_present() {
    let output = Command::new(env!("CARGO"))
        .args([
            "nextest",
            "list",
            "--locked",
            "--offline",
            "-p",
            "noko-orchestrator",
            "-p",
            "noko-mesh",
            "-p",
            "noko-knowledge",
        ])
        .env("CARGO_TERM_QUIET", "true")
        .output()
        .expect("run nextest list");
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let list = String::from_utf8(output.stdout).unwrap();
    for name in [
        "lean_bd_vectors_state_machine",
        "lean_bd_vectors_escalation",
        "lean_bd_vectors_launch_approval",
        "lean_bd_vectors_output_authorization",
        "lean_bd_vectors_receipt_issue",
        "lean_vector_names_exist_bd",
        "lean_md_vectors_ingress",
        "lean_tm_vectors_dispatch",
        "lean_vector_names_exist_mesh_ingress",
        "lean_tm_vectors_heartbeat",
        "lean_md_vectors_v2_outbox",
        "lean_vector_names_exist_mesh_outbox",
        "lean_tm_vectors_handshake",
        "lean_md_vectors_mux_priority",
        "lean_vector_names_exist_handshake",
        "lean_md_vectors_bundle_publish",
        "lean_vector_names_exist_bundle",
        "lean_md_vectors_answer_cancel_admission",
        "lean_vector_names_exist_sub",
        "lean_md_vectors_main_fence",
        "lean_md_vectors_result_commit",
        "lean_vector_names_exist_main",
        "lean_tk_vectors_distill",
        "lean_vector_names_exist_tk_distill",
    ] {
        assert!(
            list.split_whitespace()
                .any(|word| word.trim_end_matches(':') == name),
            "missing {name}"
        );
    }
}
