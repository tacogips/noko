use super::*;
use crate::{
    CommitBinding, CommitInput, ConfigBinding, GitStateRoot, RepositoryLayout, TrustedGitExecutable,
};
use noko_clock::Clock;
use std::{fs, os::unix::fs::PermissionsExt, path::Path};

#[test]
fn snapshot_checks_evidence_destination_head_and_tracking() {
    let workspace = Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .unwrap();
    let tmp = tempfile::tempdir_in(workspace.join("target")).unwrap();
    let top = tmp.path().join("work");
    let common = top.join(".git");
    for path in ["objects/info", "info", "refs/heads"] {
        fs::create_dir_all(common.join(path)).unwrap();
    }
    fs::write(common.join("HEAD"), "ref: refs/heads/task\n").unwrap();
    fs::write(common.join("index"), "index").unwrap();
    fs::write(common.join("config"), "[core]\nrepositoryformatversion=0\nbare=false\n[remote \"origin\"]\nurl=https://example.invalid/repo\nfetch=+refs/heads/*:refs/remotes/origin/*\n[branch \"task\"]\nremote=origin\nmerge=refs/heads/task\n").unwrap();
    let exe = tmp.path().join("git");
    fs::write(&exe, "fixture").unwrap();
    fs::set_permissions(&exe, fs::Permissions::from_mode(0o700)).unwrap();
    let git = TrustedGitExecutable::admit(&exe).unwrap();
    let layout = RepositoryLayout::admit(&top, &common).unwrap();
    let config = ConfigBinding::admit(&layout).unwrap();
    let root = GitStateRoot::open(&tmp.path().join("state"), &[]).unwrap();
    let bootstrap = root.bootstrap(&layout, &config, &[], || false).unwrap();
    let head = "a".repeat(40);
    let parent = "b".repeat(40);
    let reported_head = std::cell::RefCell::new(head.clone());
    let behind = std::cell::RefCell::new("0".to_owned());
    let upstream = std::cell::RefCell::new("refs/remotes/origin/task".to_owned());
    let branch_remote = std::cell::RefCell::new(Some("origin".to_owned()));
    let branch_merge = std::cell::RefCell::new(Some("refs/heads/task".to_owned()));
    let push_url = std::cell::RefCell::new(None::<String>);
    let config_diagnostic = std::cell::Cell::new(false);
    let mut run = |spec: CommandSpec| -> Result<RunResult, FsafeError> {
        let args = &spec.args;
        let last = args.last().unwrap().as_str();
        let value = if spec.stdout_limit == Some(4096) {
            match last {
                "--show-toplevel" => top.to_string_lossy().into_owned(),
                "--absolute-git-dir" | "--git-common-dir" => common.to_string_lossy().into_owned(),
                "objects" => common.join("objects").to_string_lossy().into_owned(),
                "index" => common.join("index").to_string_lossy().into_owned(),
                "--show-object-format" => "sha1".into(),
                _ => panic!("discovery {last}"),
            }
        } else if args.iter().any(|a| a == "--get-all") {
            match last {
                "branch.task.remote" | "branch.task.merge" => {
                    let value = if last.ends_with(".remote") {
                        branch_remote.borrow().clone()
                    } else {
                        branch_merge.borrow().clone()
                    };
                    return Ok(match value {
                        Some(value) => RunResult {
                            stdout: format!("{value}\n").into_bytes(),
                            ..Default::default()
                        },
                        None => RunResult {
                            exit_code: 1,
                            stderr: if config_diagnostic.get() {
                                b"config error".to_vec()
                            } else {
                                vec![]
                            },
                            ..Default::default()
                        },
                    });
                }
                "remote.origin.url" => "https://example.invalid/repo",
                "remote.origin.pushurl" => {
                    if let Some(url) = push_url.borrow().as_ref() {
                        return Ok(RunResult {
                            stdout: format!("{url}\n").into_bytes(),
                            ..Default::default()
                        });
                    }
                    return Ok(RunResult {
                        exit_code: 1,
                        ..Default::default()
                    });
                }
                _ => panic!("config {last}"),
            }
            .to_owned()
        } else if args.iter().any(|a| a == "symbolic-ref") {
            "refs/heads/task".into()
        } else if last == "HEAD^{commit}" {
            reported_head.borrow().clone()
        } else if last == "@{upstream}" {
            upstream.borrow().clone()
        } else if last.starts_with("refs/remotes/") {
            parent.clone()
        } else if args.iter().any(|a| a == "rev-list") {
            behind.borrow().clone()
        } else if args.iter().any(|a| a == "cat-file") {
            format!("tree {}\nparent {parent}\n\nmessage", "c".repeat(40))
        } else {
            panic!("unexpected command {args:?}")
        };
        Ok(RunResult {
            stdout: format!("{value}\n").into_bytes(),
            ..Default::default()
        })
    };
    let locked = bootstrap
        .discover_locked(&git, noko_clock::SystemClock.now(), &mut run)
        .unwrap();
    let input = CommitInput {
        files: vec!["x".into()],
        message: "message".into(),
    };
    let input_digest = crate::commit::input_digest(&input).unwrap();
    let binding = CommitBinding {
        repository: top.to_str().unwrap().into(),
        workflow_id: "flow".into(),
        step_id: "commit".into(),
        route: "commit".into(),
        chain_id: "chain".into(),
        workflow_execution_id: "session".into(),
        step_execution_id: "execution".into(),
        attempt: 1,
        capability_digest: "capability".into(),
    };
    let key = crate::commit::digest(&serde_json::to_vec(&serde_json::json!({"repository": binding.repository, "workflowExecutionId": binding.workflow_execution_id, "stepExecutionId": binding.step_execution_id, "attempt": binding.attempt, "renderedInputDigest": input_digest})).unwrap());
    let journal = CommitJournal {
        schema_version: 2,
        binding,
        input,
        input_digest,
        original_index_digest: "x".into(),
        prepared_index_digest: "y".into(),
        tree: "c".repeat(40),
        parent: parent.clone(),
        candidate: head.clone(),
        branch: "refs/heads/task".into(),
        operation_token: "token".into(),
    };
    let bytes = serde_json::to_vec(&journal).unwrap();
    let digest = crate::commit::digest(&bytes);
    locked
        .store()
        .create(&format!("journals/{key}.json"), &bytes)
        .unwrap();
    let link = serde_json::json!({"step_execution_id":"execution", "attempt":1, "journal_key":key, "journal_digest":digest});
    locked
        .store()
        .create(
            &format!("links/{}.json", crate::commit::digest(b"execution")),
            &serde_json::to_vec(&link).unwrap(),
        )
        .unwrap();
    let hooks = locked.store().empty_hooks().unwrap();
    let inv = GitInvocation {
        git: &git,
        repository: locked.repository(),
        empty_hooks: &hooks,
        store: locked.store(),
        deadline: noko_clock::SystemClock.now(),
    };
    let destination = ApprovedDestination {
        remote: "origin".into(),
        branch: "refs/heads/task".into(),
        url: "https://example.invalid/repo".into(),
    };
    let evidence = CommitEvidence {
        journal_key: &key,
        journal_digest: &digest,
        operation_token: "token",
        candidate: &head,
        branch: "refs/heads/task",
        execution_id: "execution",
        workflow_execution_id: "session",
        workflow_id: "flow",
        step_id: "commit",
    };
    assert_eq!(
        inspect_transport_snapshot(&locked, &inv, &destination, &evidence, &mut run)
            .unwrap()
            .behind,
        0
    );
    let foreign_session = CommitEvidence {
        workflow_execution_id: "other",
        ..evidence
    };
    assert!(
        inspect_transport_snapshot(&locked, &inv, &destination, &foreign_session, &mut run)
            .is_err()
    );
    let foreign_step = CommitEvidence {
        step_id: "other",
        ..evidence
    };
    assert!(
        inspect_transport_snapshot(&locked, &inv, &destination, &foreign_step, &mut run).is_err()
    );
    let foreign_workflow = CommitEvidence {
        workflow_id: "other",
        ..evidence
    };
    assert!(
        inspect_transport_snapshot(&locked, &inv, &destination, &foreign_workflow, &mut run)
            .is_err()
    );
    let wrong = ApprovedDestination {
        url: "https://wrong.invalid/repo".into(),
        ..destination.clone()
    };
    assert!(inspect_transport_snapshot(&locked, &inv, &wrong, &evidence, &mut run).is_err());
    let unrelated = CommitEvidence {
        execution_id: "other",
        ..evidence
    };
    assert!(inspect_transport_snapshot(&locked, &inv, &destination, &unrelated, &mut run).is_err());
    *push_url.borrow_mut() = Some("https://wrong.invalid/repo".into());
    assert!(inspect_transport_snapshot(&locked, &inv, &destination, &evidence, &mut run).is_err());
    *push_url.borrow_mut() = None;
    *upstream.borrow_mut() = "refs/remotes/origin/other".into();
    assert!(inspect_transport_snapshot(&locked, &inv, &destination, &evidence, &mut run).is_err());
    *upstream.borrow_mut() = "refs/remotes/origin/task".into();
    *reported_head.borrow_mut() = "d".repeat(40);
    assert!(inspect_transport_snapshot(&locked, &inv, &destination, &evidence, &mut run).is_err());
    *reported_head.borrow_mut() = head.clone();
    *branch_remote.borrow_mut() = None;
    assert!(inspect_transport_snapshot(&locked, &inv, &destination, &evidence, &mut run).is_err());
    *branch_merge.borrow_mut() = None;
    assert!(
        inspect_transport_snapshot(&locked, &inv, &destination, &evidence, &mut run)
            .unwrap()
            .tracking_ref
            .is_empty()
    );
    config_diagnostic.set(true);
    assert!(matches!(
        inspect_transport_snapshot(&locked, &inv, &destination, &evidence, &mut run),
        Err(TransportError::Process)
    ));
    config_diagnostic.set(false);
    *branch_remote.borrow_mut() = Some("origin".into());
    *branch_merge.borrow_mut() = Some("refs/heads/task".into());
    *behind.borrow_mut() = "1".into();
    assert_eq!(
        inspect_transport_snapshot(&locked, &inv, &destination, &evidence, &mut run)
            .unwrap()
            .behind,
        1
    );
}
