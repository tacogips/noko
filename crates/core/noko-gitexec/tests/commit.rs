use noko_gitexec::{
    CommitBackend, CommitBinding, CommitError, CommitInput, CommitJournal, FinalizationPhase,
    FinalizationStore, IndexState, Observed, finalize_commit,
};
use std::path::Path;

fn digest(data: &[u8]) -> String {
    ring::digest::digest(&ring::digest::SHA256, data)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
fn binding(attempt: u32) -> CommitBinding {
    CommitBinding {
        repository: "repo-identity".into(),
        workflow_id: "workflow".into(),
        step_id: "step".into(),
        route: "commit".into(),
        chain_id: "b".repeat(64),
        workflow_execution_id: "session".into(),
        step_execution_id: format!("step-{attempt}"),
        attempt,
        capability_digest: "a".repeat(64),
    }
}
fn input() -> CommitInput {
    CommitInput {
        files: vec!["file.txt".into()],
        message: "Message".into(),
    }
}
fn input_digest(input: &CommitInput) -> String {
    digest(&serde_json::to_vec(&serde_json::json!({"files":input.files,"message":input.message,"operation":"noko/git-commit"})).unwrap())
}
struct Fake {
    state: Observed,
    failure: Option<FinalizationPhase>,
    advances: usize,
    prepares: usize,
    syncs: usize,
    tokens: Vec<String>,
    locked: bool,
}
impl Fake {
    fn new() -> Self {
        Self {
            state: Observed {
                head: "1".repeat(40),
                branch: "refs/heads/task".into(),
                head_branch: "refs/heads/task".into(),
                index: IndexState::Compatible,
                seen: false,
            },
            failure: None,
            advances: 0,
            prepares: 0,
            syncs: 0,
            tokens: Vec::new(),
            locked: false,
        }
    }
}
impl CommitBackend for Fake {
    fn prepare(
        &mut self,
        binding: &CommitBinding,
        input: &CommitInput,
        token: &str,
    ) -> Result<(CommitJournal, Vec<u8>), CommitError> {
        self.prepares += 1;
        Ok((
            CommitJournal {
                schema_version: 2,
                binding: binding.clone(),
                input: input.clone(),
                input_digest: input_digest(input),
                original_index_digest: digest(b"original"),
                prepared_index_digest: digest(b"prepared"),
                tree: "3".repeat(40),
                parent: "1".repeat(40),
                candidate: "2".repeat(40),
                branch: "refs/heads/task".into(),
                operation_token: token.into(),
            },
            b"prepared".to_vec(),
        ))
    }
    fn verify(&mut self, journal: &CommitJournal, index: &[u8]) -> Result<(), CommitError> {
        if digest(index) == journal.prepared_index_digest {
            Ok(())
        } else {
            Err(CommitError::Binding)
        }
    }
    fn observe(&mut self, _: &CommitJournal) -> Result<Observed, CommitError> {
        if self.locked {
            return Err(CommitError::Ambiguous);
        }
        Ok(self.state.clone())
    }
    fn advance(&mut self, journal: &CommitJournal) -> Result<(), CommitError> {
        if self.state.head != journal.parent {
            return Err(CommitError::Ambiguous);
        }
        self.tokens.push(journal.operation_token.clone());
        self.state.head = journal.candidate.clone();
        self.state.seen = true;
        self.advances += 1;
        Ok(())
    }
    fn sync_index(&mut self, _: &CommitJournal) -> Result<(), CommitError> {
        self.syncs += 1;
        self.state.index = IndexState::AtCandidate;
        Ok(())
    }
    fn phase(&mut self, phase: FinalizationPhase) -> Result<(), CommitError> {
        if self.failure == Some(phase) {
            self.failure = None;
            return Err(CommitError::Backend("injected".into()));
        }
        Ok(())
    }
}
fn fixture() -> (tempfile::TempDir, FinalizationStore) {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../target");
    let temp = tempfile::tempdir_in(root.canonicalize().unwrap()).unwrap();
    let repo = temp.path().join("repo");
    std::fs::create_dir(&repo).unwrap();
    let store = FinalizationStore::open(&temp.path().join("state"), &repo, &[]).unwrap();
    (temp, store)
}
#[test]
fn recovery_phases_are_idempotent() {
    for phase in [
        FinalizationPhase::CanonicalRead,
        FinalizationPhase::PreparedIndex,
        FinalizationPhase::Journal,
        FinalizationPhase::IndexLock,
        FinalizationPhase::RefUpdate,
        FinalizationPhase::IndexPublication,
        FinalizationPhase::OutputPublication,
    ] {
        let (_temp, store) = fixture();
        let mut fake = Fake::new();
        fake.failure = Some(phase);
        assert!(finalize_commit(&store, &mut fake, &binding(1), &input(), &[]).is_err());
        if phase == FinalizationPhase::Journal {
            assert!(
                std::fs::read_dir(store.path().join("links"))
                    .unwrap()
                    .next()
                    .is_none()
            );
            assert_eq!(
                std::fs::read_dir(store.path().join("journals"))
                    .unwrap()
                    .count(),
                1
            );
        }
        let result =
            finalize_commit(&store, &mut fake, &binding(2), &input(), &["step-1".into()]).unwrap();
        assert_eq!(fake.advances, 1);
        if phase == FinalizationPhase::Journal {
            assert_eq!(fake.prepares, 1);
        }
        assert_eq!(
            result.already_committed,
            !matches!(
                phase,
                FinalizationPhase::CanonicalRead | FinalizationPhase::PreparedIndex
            )
        );
        let third = finalize_commit(
            &store,
            &mut fake,
            &binding(3),
            &input(),
            &["step-2".into(), "step-1".into()],
        )
        .unwrap();
        assert!(third.already_committed);
        assert_eq!(fake.advances, 1);
    }
}
#[test]
fn replay_rejects_wrong_binding_and_reset() {
    let (_temp, store) = fixture();
    let mut fake = Fake::new();
    finalize_commit(&store, &mut fake, &binding(1), &input(), &[]).unwrap();
    for field in 0..6 {
        let mut b = binding(2);
        match field {
            0 => b.repository = "other".into(),
            1 => b.workflow_execution_id = "other".into(),
            2 => b.capability_digest = "b".repeat(64),
            3 => b.workflow_id = "other".into(),
            4 => b.step_id = "other".into(),
            _ => b.chain_id = "c".repeat(64),
        };
        assert!(matches!(
            finalize_commit(&store, &mut fake, &b, &input(), &["step-1".into()]),
            Err(CommitError::Binding)
        ));
    }
    let mut wrong_route = binding(2);
    wrong_route.route = "push".into();
    assert!(matches!(
        finalize_commit(
            &store,
            &mut fake,
            &wrong_route,
            &input(),
            &["step-1".into()]
        ),
        Err(CommitError::InvalidInput)
    ));
    fake.state.head = "1".repeat(40);
    fake.state.index = IndexState::Compatible;
    assert!(matches!(
        finalize_commit(&store, &mut fake, &binding(2), &input(), &["step-1".into()]),
        Err(CommitError::Ambiguous)
    ));
    assert_eq!(fake.advances, 1);
}
#[test]
fn same_execution_recovers_journal_without_link() {
    let (_temp, store) = fixture();
    let mut fake = Fake::new();
    fake.failure = Some(FinalizationPhase::Journal);
    assert!(finalize_commit(&store, &mut fake, &binding(1), &input(), &[]).is_err());
    let result = finalize_commit(&store, &mut fake, &binding(1), &input(), &[]).unwrap();
    assert!(result.already_committed);
    assert_eq!(fake.prepares, 1);
    assert_eq!(fake.advances, 1);
}
#[test]
fn same_execution_reuses_replay_alias() {
    let (_temp, store) = fixture();
    let mut fake = Fake::new();
    finalize_commit(&store, &mut fake, &binding(1), &input(), &[]).unwrap();
    let predecessors = vec!["step-1".into()];
    finalize_commit(&store, &mut fake, &binding(2), &input(), &predecessors).unwrap();
    let result = finalize_commit(&store, &mut fake, &binding(2), &input(), &predecessors).unwrap();
    assert!(result.already_committed);
    assert_eq!(fake.prepares, 1);
    assert_eq!(fake.advances, 1);
    let mut changed = input();
    changed.message = "Different".into();
    assert!(matches!(
        finalize_commit(&store, &mut fake, &binding(2), &changed, &predecessors),
        Err(CommitError::Binding)
    ));
}
#[test]
fn foreign_lock_and_invalid_paths_are_rejected() {
    let (_temp, store) = fixture();
    let mut fake = Fake::new();
    fake.locked = true;
    assert!(finalize_commit(&store, &mut fake, &binding(1), &input(), &[]).is_err());
    assert!(fake.locked);
    let mut bad = input();
    bad.files = vec!["../escape".into()];
    assert!(matches!(
        finalize_commit(&store, &mut fake, &binding(2), &bad, &["step-1".into()]),
        Err(CommitError::InvalidInput)
    ));
}

#[test]
fn reconciliation_matrix_preserves_owner_changes_and_never_repeats_seen_cas() {
    for (seen, head, index, outcome, advances, syncs) in [
        (true, 'c', IndexState::AtCandidate, "synchronized", 0, 0),
        (true, 'c', IndexState::Compatible, "synchronized", 0, 1),
        (true, 'c', IndexState::Conflict, "conflict", 0, 0),
        (true, 'p', IndexState::Compatible, "ambiguous", 0, 0),
        (false, 'p', IndexState::Compatible, "synchronized", 1, 1),
        (false, 'm', IndexState::Compatible, "moved", 0, 0),
        (false, 'c', IndexState::Compatible, "ambiguous", 0, 0),
        (false, 'p', IndexState::Conflict, "ambiguous", 0, 0),
    ] {
        let (_temp, store) = fixture();
        let mut fake = Fake::new();
        fake.failure = Some(FinalizationPhase::RefUpdate);
        assert!(finalize_commit(&store, &mut fake, &binding(1), &input(), &[]).is_err());
        fake.state.seen = seen;
        fake.state.head = match head {
            'p' => "1",
            'c' => "2",
            _ => "4",
        }
        .repeat(40);
        fake.state.index = index;
        let result = finalize_commit(&store, &mut fake, &binding(2), &input(), &["step-1".into()]);
        match outcome {
            "synchronized" => assert!(result.unwrap().index_synchronized),
            "conflict" => assert!(!result.unwrap().index_synchronized),
            "moved" => assert!(matches!(result, Err(CommitError::BranchMoved))),
            _ => assert!(matches!(result, Err(CommitError::Ambiguous))),
        }
        assert_eq!(fake.advances, advances);
        assert_eq!(fake.syncs, syncs);
    }
}

#[test]
fn symbolic_head_change_fails_closed() {
    let (_temp, store) = fixture();
    let mut fake = Fake::new();
    fake.state.head_branch = "refs/heads/other".into();
    assert!(matches!(
        finalize_commit(&store, &mut fake, &binding(1), &input(), &[]),
        Err(CommitError::Ambiguous)
    ));
    assert_eq!(fake.advances, 0);
}

#[test]
fn branch_moved_is_durable_even_if_head_is_reset() {
    let (_temp, store) = fixture();
    let mut fake = Fake::new();
    fake.state.head = "4".repeat(40);
    assert!(matches!(
        finalize_commit(&store, &mut fake, &binding(1), &input(), &[]),
        Err(CommitError::BranchMoved)
    ));
    fake.state.head = "1".repeat(40);
    assert!(matches!(
        finalize_commit(&store, &mut fake, &binding(2), &input(), &["step-1".into()]),
        Err(CommitError::BranchMoved)
    ));
    assert_eq!(fake.advances, 0);
}

#[test]
fn real_commit_preserves_dash_and_comma_filenames() {
    use noko_clock::Clock;
    use noko_gitexec::{
        GitInvocation, GitStateRoot, PreparePolicy, RepositoryIdentity, TrustedGitExecutable,
        prepare_commit,
    };
    use std::io::Write;
    use std::process::{Command, Stdio};

    let (temp, _) = fixture();
    let repo = temp.path().join("work");
    std::fs::create_dir(&repo).unwrap();
    let git = Path::new("/usr/bin/git");
    let setup = |args: &[&str]| {
        let output = Command::new(git)
            .args(args)
            .current_dir(&repo)
            .env_clear()
            .env("GIT_AUTHOR_NAME", "Test")
            .env("GIT_AUTHOR_EMAIL", "")
            .env("GIT_COMMITTER_NAME", "Test")
            .env("GIT_COMMITTER_EMAIL", "")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        output.stdout
    };
    setup(&["init", "-q"]);
    std::fs::write(repo.join("initial"), b"initial").unwrap();
    setup(&["add", "--", "initial"]);
    setup(&["commit", "-qm", "initial"]);
    let names = ["-notes.md", "notes,2026.md", "-notes,2026.md"];
    for name in names {
        std::fs::write(repo.join(name), name).unwrap();
    }

    let executable = TrustedGitExecutable::admit(git).unwrap();
    let bootstrap = FinalizationStore::open(&temp.path().join("discovery"), &repo, &[]).unwrap();
    let hooks = bootstrap.empty_hooks().unwrap();
    let deadline = noko_clock::SystemClock.now() + std::time::Duration::from_secs(30);
    let mut run = |spec: noko_procrun::CommandSpec| {
        let mut command = Command::new(git);
        command
            .args(&spec.args)
            .env_clear()
            .env("GIT_AUTHOR_NAME", "Test")
            .env("GIT_AUTHOR_EMAIL", "")
            .env("GIT_COMMITTER_NAME", "Test")
            .env("GIT_COMMITTER_EMAIL", "")
            .envs(spec.env)
            .current_dir(spec.dir.unwrap());
        command.stdout(Stdio::piped()).stderr(Stdio::piped());
        if spec.stdin.is_some() {
            command.stdin(Stdio::piped());
        }
        let mut child = command.spawn().unwrap();
        if let Some(input) = spec.stdin {
            child.stdin.take().unwrap().write_all(&input).unwrap();
        }
        let output = child.wait_with_output().unwrap();
        if !output.status.success() {
            eprintln!(
                "git {:?}: {}",
                spec.args,
                String::from_utf8_lossy(&output.stderr)
            );
        }
        Ok(noko_procrun::RunResult {
            stdout: output.stdout,
            stderr: output.stderr,
            exit_code: output.status.code().unwrap_or(1),
            ..Default::default()
        })
    };
    let repository =
        RepositoryIdentity::discover(&repo, &executable, &hooks, deadline, &mut run).unwrap();
    let state = GitStateRoot::open(&temp.path().join("git-state"), &[]).unwrap();
    let store = state.store(&repository, &[]).unwrap();
    let hooks = store.empty_hooks().unwrap();
    let invocation = GitInvocation {
        git: &executable,
        repository: &repository,
        empty_hooks: &hooks,
        store: &store,
        deadline,
    };
    let input = CommitInput {
        files: names.into_iter().map(str::to_owned).collect(),
        message: "test".into(),
    };
    let (journal, _) = prepare_commit(
        &invocation,
        &store,
        &binding(1),
        &input,
        &"a".repeat(32),
        &PreparePolicy {
            verified_owner_noreply: None,
            environment: &[],
        },
        &mut run,
    )
    .unwrap();
    let tree = setup(&["ls-tree", "--name-only", "-z", &journal.candidate]);
    let entries: Vec<_> = tree.split(|b| *b == 0).collect();
    for name in names {
        assert!(entries.contains(&name.as_bytes()), "missing {name}");
    }
}
