use noko_clock::Clock;
use noko_gitexec::{
    ApprovedDestination, FinalizationStore, ProcessTransport, RepositoryIdentity, TransportError,
    TransportPort, TransportProcess, TrustedGitExecutable,
};
use noko_procrun::{CommandSpec, RunResult};
use std::{
    cell::RefCell, collections::VecDeque, fs, os::unix::fs::PermissionsExt, path::PathBuf, rc::Rc,
};

#[derive(Default)]
struct Fake {
    commands: Rc<RefCell<Vec<Vec<String>>>>,
    results: VecDeque<Result<RunResult, TransportError>>,
}
impl TransportProcess for Fake {
    fn run(&mut self, spec: CommandSpec) -> Result<RunResult, TransportError> {
        assert!(!spec.inherit_env);
        assert!(!spec.env.iter().any(|(key, _)| key == "GIT_GRAFT_FILE"));
        assert_eq!(spec.path, PathBuf::from("/dev/fd/3"));
        assert_eq!(spec.extra_files.len(), 2);
        assert!(spec.deadline.is_some());
        assert_eq!(spec.output_limit, Some(4096));
        assert!(
            spec.env
                .contains(&("GIT_CONFIG_GLOBAL".into(), "/dev/null".into()))
        );
        self.commands.borrow_mut().push(spec.args);
        self.results.pop_front().unwrap()
    }
}
fn result(out: String) -> Result<RunResult, TransportError> {
    Ok(RunResult {
        stdout: out.into_bytes(),
        ..RunResult::default()
    })
}
fn test_fixture() -> (
    tempfile::TempDir,
    TrustedGitExecutable,
    FinalizationStore,
    RepositoryIdentity,
) {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../target/test-tmp/transport-process");
    fs::create_dir_all(&root).unwrap();
    let dir = tempfile::Builder::new()
        .tempdir_in(root.canonicalize().unwrap())
        .unwrap();
    let exe = dir.path().join("git");
    fs::write(&exe, "fixture").unwrap();
    fs::set_permissions(&exe, fs::Permissions::from_mode(0o700)).unwrap();
    let git = TrustedGitExecutable::admit(&exe).unwrap();
    let repo = dir.path().join("repo");
    fs::create_dir_all(repo.join(".git/objects")).unwrap();
    fs::write(repo.join(".git/index"), "synthetic").unwrap();
    let store = FinalizationStore::open(&dir.path().join("state"), &repo, &[]).unwrap();
    let hooks = store.empty_hooks().unwrap();
    let mut discover = |command: CommandSpec| {
        let value = match command.args.last().unwrap().as_str() {
            "--show-toplevel" => repo.clone(),
            "--absolute-git-dir" | "--git-common-dir" => repo.join(".git"),
            "objects" => repo.join(".git/objects"),
            "index" => repo.join(".git/index"),
            "--show-object-format" => PathBuf::from("sha1"),
            _ => panic!("unexpected query"),
        };
        Ok(RunResult {
            stdout: format!("{}\n", value.display()).into_bytes(),
            ..RunResult::default()
        })
    };
    let source = RepositoryIdentity::discover(
        &repo,
        &git,
        &hooks,
        noko_clock::SystemClock.now(),
        &mut discover,
    )
    .unwrap();
    (dir, git, store, source)
}
fn destination() -> ApprovedDestination {
    ApprovedDestination {
        remote: "origin".into(),
        branch: "refs/heads/task".into(),
        url: "https://example.invalid/repo".into(),
    }
}

#[test]
fn leased_push_constructs_exact_commands_and_cleans_only_owned_scratch() {
    let (fixture, git, store, source) = test_fixture();
    let head = "a".repeat(40);
    let old = "b".repeat(40);
    let commands = Rc::new(RefCell::new(Vec::new()));
    let fake = Fake {
        commands: commands.clone(),
        results: [
            result(String::new()),
            result(String::new()),
            result(String::new()),
            result(String::new()),
            result(String::new()),
            result(String::new()),
            result(String::new()),
            result(format!("{head}\trefs/heads/task\n")),
        ]
        .into(),
    };
    let dest = destination();
    let mut port = ProcessTransport::new(
        &store,
        &source,
        &git,
        &git,
        dest.clone(),
        (5000, 4096),
        fake,
    )
    .unwrap();
    let isolation = port.isolation().clone();
    let scratch = isolation.bare_repository.parent().unwrap().to_owned();
    let unrelated = store.path().join("transport/unrelated");
    fs::create_dir(&unrelated).unwrap();
    port.push(&isolation, &dest, &head, Some(&old)).unwrap();
    let calls = commands.borrow();
    let prefix = vec![
        "--no-replace-objects".to_string(),
        "--git-dir".into(),
        isolation.bare_repository.to_str().unwrap().into(),
        "-c".into(),
        format!("core.hooksPath={}", scratch.join("hooks").display()),
        "-c".into(),
        "core.fsmonitor=false".into(),
        "-c".into(),
        "credential.helper=".into(),
        "-c".into(),
        "credential.helper=/dev/fd/4".into(),
        "-c".into(),
        "credential.interactive=never".into(),
        "-c".into(),
        "http.proxy=".into(),
        "-c".into(),
        "http.extraHeader=".into(),
        "-c".into(),
        "http.cookieFile=".into(),
        "-c".into(),
        "http.followRedirects=false".into(),
        "-c".into(),
        "protocol.allow=never".into(),
        "-c".into(),
        "protocol.https.allow=always".into(),
    ];
    let expected = vec![
        vec!["cat-file".into(), "-e".into(), format!("{head}^{{commit}}")],
        vec!["cat-file".into(), "-e".into(), format!("{head}^{{commit}}")],
        vec![
            "fetch".into(),
            "--no-tags".into(),
            "--no-write-fetch-head".into(),
            "--no-recurse-submodules".into(),
            "--".into(),
            dest.url.clone(),
            old.clone(),
        ],
        vec!["cat-file".into(), "-e".into(), format!("{old}^{{commit}}")],
        vec![
            "merge-base".into(),
            "--is-ancestor".into(),
            old.clone(),
            head.clone(),
        ],
        vec![
            "update-ref".into(),
            "refs/heads/noko-source".into(),
            head.clone(),
        ],
        vec![
            "push".into(),
            "--porcelain".into(),
            format!("--force-with-lease={}:{}", dest.branch, old),
            "--".into(),
            dest.url.clone(),
            format!("refs/heads/noko-source:{}", dest.branch),
        ],
        vec![
            "ls-remote".into(),
            "--refs".into(),
            "--".into(),
            dest.url.clone(),
            dest.branch.clone(),
        ],
    ];
    assert_eq!(calls.len(), expected.len());
    for (actual, suffix) in calls.iter().zip(expected) {
        let mut full = prefix.clone();
        full.extend(suffix);
        assert_eq!(*actual, full);
    }
    drop(calls);
    port.cleanup().unwrap();
    assert!(!scratch.exists());
    assert!(unrelated.exists());
    drop(fixture);
}

#[test]
fn rejects_foreign_destination_and_retains_scratch_on_unverified_process() {
    let (_fixture, git, store, source) = test_fixture();
    let fake = Fake {
        commands: Rc::default(),
        results: [Err(TransportError::Process)].into(),
    };
    let dest = destination();
    let mut port = ProcessTransport::new(
        &store,
        &source,
        &git,
        &git,
        dest.clone(),
        (5000, 4096),
        fake,
    )
    .unwrap();
    let isolation = port.isolation().clone();
    let scratch = isolation.bare_repository.parent().unwrap().to_owned();
    let mut foreign = dest.clone();
    foreign.url.push_str("-other");
    assert_eq!(
        port.remote_tip(&isolation, &foreign),
        Err(TransportError::Admission)
    );
    assert_eq!(
        port.remote_tip(&isolation, &dest),
        Err(TransportError::Process)
    );
    assert!(port.cleanup().is_err());
    assert!(scratch.exists());
}

#[test]
fn creation_push_uses_exact_empty_expected_old_lease() {
    let (_fixture, git, store, source) = test_fixture();
    let head = "a".repeat(40);
    let commands = Rc::new(RefCell::new(Vec::new()));
    let fake = Fake {
        commands: commands.clone(),
        results: [
            result(String::new()),
            result(String::new()),
            result(String::new()),
            result(format!("{head}\trefs/heads/task\n")),
        ]
        .into(),
    };
    let dest = destination();
    let mut port = ProcessTransport::new(
        &store,
        &source,
        &git,
        &git,
        dest.clone(),
        (5000, 4096),
        fake,
    )
    .unwrap();
    let isolation = port.isolation().clone();
    port.push(&isolation, &dest, &head, None).unwrap();
    let calls = commands.borrow();
    let push = calls
        .iter()
        .find(|args| args.iter().any(|arg| arg == "push"))
        .unwrap();
    assert!(push.contains(&format!("--force-with-lease={}:", dest.branch)));
    assert_eq!(
        push.iter()
            .filter(|arg| arg.starts_with("--force-with-lease="))
            .count(),
        1
    );
}
