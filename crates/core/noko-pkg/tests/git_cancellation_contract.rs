//! The caller's cancellation token must reach every git subprocess.
#![cfg(unix)]

use noko_clock::FakeClock;
use noko_pkg::{
    github::{GitEnvironment, GitHubError, GitHubSource, checkout, checkout_from_env},
    integrity::inspect_package,
    materialize::{self, MaterializeError},
    publish::{
        PublishError, PublishMode, PublishRequest, PullRequestRequest, PullRequestTransport,
        publish, publish_local_registry_cancellable,
    },
};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult, SystemProcessRunner};
use std::{
    fs,
    future::Future,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    pin::Pin,
    sync::Mutex,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

const REVISION: &str = "0123456789abcdef0123456789abcdef01234567";
const LIMIT: Duration = Duration::from_secs(20);
/// Launching a freshly written script can be slow on a loaded machine.
const STARTUP_LIMIT: Duration = Duration::from_secs(60);

/// Cancels the caller's token when `verb` starts, then waits for the token it
/// was handed. An unlinked token never fires and the command "succeeds".
struct CancelOn {
    verb: &'static str,
    caller: CancellationToken,
    verbs: Mutex<Vec<String>>,
}

impl CancelOn {
    fn new(verb: &'static str, caller: &CancellationToken) -> Self {
        Self {
            verb,
            caller: caller.clone(),
            verbs: Mutex::default(),
        }
    }

    fn verbs(&self) -> Vec<String> {
        self.verbs.lock().unwrap().clone()
    }
}

impl ProcessRunner for CancelOn {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        let verb = if spec.args[0] == "-C" {
            spec.args[2].clone()
        } else {
            spec.args[0].clone()
        };
        self.verbs.lock().unwrap().push(verb.clone());
        Box::pin(async move {
            if verb == self.verb {
                self.caller.cancel();
                if tokio::time::timeout(Duration::from_secs(2), cancel.cancelled())
                    .await
                    .is_ok()
                {
                    return Err(ProcrunError::Cancelled);
                }
            }
            let stdout = match verb.as_str() {
                "rev-parse" => format!("{REVISION}\n").into_bytes(),
                "remote" => b"https://github.com/example/registry\n".to_vec(),
                _ => Vec::new(),
            };
            Ok(RunResult {
                stdout,
                ..RunResult::default()
            })
        })
    }
}

struct NoPullRequest;
impl PullRequestTransport for NoPullRequest {
    fn create<'a>(
        &'a self,
        _: &'a PullRequestRequest,
    ) -> Pin<Box<dyn Future<Output = Result<String, PublishError>> + Send + 'a>> {
        panic!("a cancelled publication must not create a pull request")
    }
}

fn source() -> GitHubSource {
    GitHubSource::parse("https://github.com/owner/repo").unwrap()
}

fn alive(pid: &str) -> bool {
    std::process::Command::new("/bin/kill")
        .args(["-0", pid])
        .stderr(std::process::Stdio::null())
        .status()
        .unwrap()
        .success()
}

#[tokio::test]
async fn cancelling_checkout_terminates_the_running_git_process_group() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let work = base.join("work");
    fs::create_dir(&work).unwrap();
    let git = base.join("git");
    // The child stands in for a transport helper spawned by git.
    fs::write(
        &git,
        "#!/bin/sh\nsleep 120 &\necho \"$$ $!\" > \"$0.tmp\"\nmv \"$0.tmp\" \"$0.pids\"\nwait\n",
    )
    .unwrap();
    fs::set_permissions(&git, fs::Permissions::from_mode(0o755)).unwrap();
    let pids = base.join("git.pids");
    let cancel = CancellationToken::new();
    let source = source();
    let mut running = Box::pin(checkout(
        &source,
        &work,
        None,
        &SystemProcessRunner,
        &git,
        &cancel,
    ));
    let started = async {
        while !pids.exists() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    };
    tokio::time::timeout(STARTUP_LIMIT, async {
        tokio::select! {
            result = &mut running => panic!("checkout ended before cancellation: {result:?}"),
            () = started => {}
        }
    })
    .await
    .expect("git did not start");
    cancel.cancel();
    let result = tokio::time::timeout(LIMIT, running)
        .await
        .expect("cancellation did not reach git");
    assert!(matches!(result, Err(GitHubError::Cancelled)), "{result:?}");
    let pids = fs::read_to_string(pids).unwrap();
    for pid in pids.split_whitespace() {
        tokio::time::timeout(LIMIT, async {
            while alive(pid) {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("git process survived cancellation");
    }
    assert_eq!(fs::read_dir(work).unwrap().count(), 0);
}

#[tokio::test]
async fn cancelled_checkout_entry_points_start_no_further_git_command() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let git = base.join("git");
    fs::write(&git, b"fake").unwrap();
    let environment = GitEnvironment {
        noko_git_executable: Some(git.clone().into_os_string()),
        ..Default::default()
    };

    let cancel = CancellationToken::new();
    cancel.cancel();
    let runner = CancelOn::new("clone", &cancel);
    let result = checkout_from_env(&source(), &base, None, &runner, &environment, &cancel).await;
    assert!(matches!(result, Err(GitHubError::Cancelled)), "{result:?}");
    assert!(runner.verbs().is_empty());

    let cancel = CancellationToken::new();
    let runner = CancelOn::new("clone", &cancel);
    let result =
        materialize::github_cancellable(&source(), &base, None, &runner, &git, None, &cancel).await;
    assert!(
        matches!(
            result,
            Err(MaterializeError::GitHub(GitHubError::Cancelled))
        ),
        "{:?}",
        result.err()
    );
    assert_eq!(runner.verbs(), ["clone"]);
}

struct Publication {
    _temp: tempfile::TempDir,
    root: PathBuf,
    request: PublishRequest,
    environment: GitEnvironment,
}

impl Publication {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let package = root.join("source");
        fs::create_dir_all(package.join("bin")).unwrap();
        fs::write(
            package.join("noko-plugin.toml"),
            "id = \"fixture\"\nname = \"Fixture\"\nversion = \"1.0.0\"\n[[actions]]\n\
             name = \"run\"\nexecutable = \"bin/run\"\nworkflow_ids = [\"noko/example\"]\n\
             host_scopes = [\"read\"]\n",
        )
        .unwrap();
        write_executable(&package.join("bin/run"));
        fs::create_dir(root.join("work")).unwrap();
        fs::create_dir_all(root.join("registry/.git")).unwrap();
        let git = root.join("git");
        write_executable(&git);
        let request = PublishRequest {
            source: package.clone(),
            working_directory: root.join("work"),
            registry_root: root.join("registry"),
            registry_id: "main".into(),
            registry_url: Some("https://github.com/example/registry".into()),
            dry_run: false,
            yes: true,
            force: false,
            mode: PublishMode::PullRequest,
            branch: "main".into(),
            trusted_digest: Some(inspect_package(&package).unwrap().digest().to_owned()),
            source_revision: Some(REVISION.into()),
        };
        Self {
            _temp: temp,
            root,
            request,
            environment: GitEnvironment {
                noko_git_executable: Some(git.into_os_string()),
                ..Default::default()
            },
        }
    }

    async fn run(&self, runner: &CancelOn, local_only: bool) -> PublishError {
        let clock = FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap());
        let (request, environment) = (&self.request, &self.environment);
        let result = if local_only {
            publish_local_registry_cancellable(
                request,
                &clock,
                runner,
                environment,
                &NoPullRequest,
                &runner.caller,
            )
            .await
        } else {
            publish(
                request,
                &clock,
                runner,
                environment,
                &NoPullRequest,
                &runner.caller,
            )
            .await
        };
        result.unwrap_err()
    }
}

fn write_executable(path: &Path) {
    fs::write(path, b"#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
}

#[tokio::test]
async fn publication_entry_points_forward_cancellation_before_registry_changes() {
    for (local_only, verb) in [(false, "rev-parse"), (false, "remote"), (true, "status")] {
        let fixture = Publication::new();
        let cancel = CancellationToken::new();
        let runner = CancelOn::new(verb, &cancel);
        let error = fixture.run(&runner, local_only).await;
        assert!(
            matches!(error, PublishError::Git(GitHubError::Cancelled)),
            "{verb}: {error:?}"
        );
        assert_eq!(runner.verbs().last().unwrap(), verb);
        assert!(!fixture.root.join("registry/packages").exists());
    }
}

#[tokio::test]
async fn cancellation_during_commit_construction_still_rolls_the_registry_back() {
    let fixture = Publication::new();
    let cancel = CancellationToken::new();
    let runner = CancelOn::new("read-tree", &cancel);
    let error = fixture.run(&runner, false).await;
    assert!(
        matches!(error, PublishError::BeforeAdd(GitHubError::Cancelled)),
        "{error:?}"
    );
    // Only the read-only rollback probe may follow the cancelled command.
    let verbs = runner.verbs();
    assert_eq!(verbs[verbs.len() - 2..], ["read-tree", "rev-parse"]);
    assert!(!fixture.root.join("registry/packages").exists());
    assert!(!fixture.root.join("registry/registry").exists());
}
