use crate::{github::run_git, registries::github_repository};
use noko_procrun::ProcessRunner;
use std::path::Path;
use tokio_util::sync::CancellationToken;

/// A configured registry does not have exactly one matching fetch and push destination.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[error("registry checkout origin does not match the configured GitHub repository")]
pub(super) struct DestinationMismatch;

pub(super) async fn verify(
    runner: &dyn ProcessRunner,
    executable: &Path,
    cwd: &Path,
    checkout: &Path,
    configured: &str,
    cancel: &CancellationToken,
) -> Result<(), DestinationMismatch> {
    let configured = github_repository(configured).ok_or(DestinationMismatch)?;
    let checkout = checkout.to_str().ok_or(DestinationMismatch)?;
    for push in [false, true] {
        let mut args = vec![
            "-C".into(),
            checkout.into(),
            "remote".into(),
            "get-url".into(),
        ];
        if push {
            args.push("--push".into());
        }
        args.extend(["--all".into(), "origin".into()]);
        // Git resolves insteadOf and pushInsteadOf to report effective URLs.
        // Its diagnostics and stdout may contain credentials from the checkout.
        let result = run_git(runner, executable, cwd, args, cancel)
            .await
            .map_err(|_| DestinationMismatch)?;
        let observed = reported_repository(&result.stdout).ok_or(DestinationMismatch)?;
        if !observed.0.eq_ignore_ascii_case(configured.0)
            || !observed.1.eq_ignore_ascii_case(configured.1)
        {
            return Err(DestinationMismatch);
        }
    }
    Ok(())
}

fn reported_repository(stdout: &[u8]) -> Option<(&str, &str)> {
    let stdout = std::str::from_utf8(stdout).ok()?;
    // Git writes each URL followed by LF. A second line, even an empty one,
    // must not be erased by trimming the entire output.
    github_repository(stdout.strip_suffix('\n').unwrap_or(stdout))
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_procrun::{CommandSpec, ProcrunError, RunResult};
    use std::{collections::VecDeque, future::Future, path::PathBuf, pin::Pin, sync::Mutex};
    use tokio_util::sync::CancellationToken;

    #[derive(Default)]
    struct FakeGit {
        replies: Mutex<VecDeque<RunResult>>,
        commands: Mutex<Vec<CommandSpec>>,
    }

    impl ProcessRunner for FakeGit {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async move {
                self.commands.lock().unwrap().push(spec);
                Ok(self
                    .replies
                    .lock()
                    .unwrap()
                    .pop_front()
                    .expect("unexpected Git command"))
            })
        }
    }

    fn output(stdout: &[u8]) -> RunResult {
        RunResult {
            stdout: stdout.into(),
            ..RunResult::default()
        }
    }

    async fn check(git: &FakeGit, configured: &str) -> Result<(), DestinationMismatch> {
        verify(
            git,
            Path::new("/fake/git"),
            Path::new("/fixture/working"),
            Path::new("/fixture/checkout with spaces"),
            configured,
            &CancellationToken::new(),
        )
        .await
    }

    #[tokio::test]
    async fn destination_checks_exact_fetch_and_push_argv_and_canonical_repo() {
        let git = FakeGit::default();
        git.replies.lock().unwrap().extend([
            output(b"https://github.com/Test-Owner/REPO.git/\n"),
            output(b"https://github.com/test-owner/repo/\n"),
        ]);
        check(&git, "https://github.com/test-owner/repo.git")
            .await
            .unwrap();
        let commands = git.commands.lock().unwrap();
        assert_eq!(commands.len(), 2);
        assert_eq!(
            commands[0].args,
            [
                "-C",
                "/fixture/checkout with spaces",
                "remote",
                "get-url",
                "--all",
                "origin"
            ]
        );
        assert_eq!(
            commands[1].args,
            [
                "-C",
                "/fixture/checkout with spaces",
                "remote",
                "get-url",
                "--push",
                "--all",
                "origin"
            ]
        );
        for cmd in commands.iter() {
            assert_eq!(cmd.path, PathBuf::from("/fake/git"));
            assert_eq!(cmd.dir.as_deref(), Some(Path::new("/fixture/working")));
        }
    }

    #[tokio::test]
    async fn destination_rejects_missing_multiple_and_unsafe_effective_origins() {
        const VALID: &[u8] = b"https://github.com/team/repo\n";
        let invalid: &[&[u8]] = &[
            b"",
            b"https://github.com/team/repo\nhttps://github.com/team/repo\n",
            b"https://github.com/team/repo\n\n",
            b"https://github.com/team/other\n",
            b"https://user:fixture-secret@github.com/team/repo\n",
            b"https://github.com/team/repo?token=fixture-secret\n",
            b"https://github.com/team/repo/tree/main\n",
            b"https://github.com:443/team/repo\n",
            b"https://github.com/team/%72epo\n",
            b"http://github.com/team/repo\n",
            b"git@github.com:team/repo.git\n",
            b" https://github.com/team/repo\n",
            b"https://github.com/team/repo\xff\n",
        ];
        for origin in invalid {
            for (replies, count) in [
                (VecDeque::from([output(origin)]), 1),
                (VecDeque::from([output(VALID), output(origin)]), 2),
            ] {
                let git = FakeGit {
                    replies: Mutex::new(replies),
                    ..FakeGit::default()
                };
                assert_eq!(
                    check(&git, "https://github.com/team/repo").await,
                    Err(DestinationMismatch)
                );
                assert_eq!(git.commands.lock().unwrap().len(), count);
            }
        }
    }

    #[tokio::test]
    async fn destination_drops_raw_git_diagnostics_and_refuses_untrusted_configuration() {
        let git = FakeGit::default();
        let error = check(&git, "https://user:fixture-secret@github.com/team/repo")
            .await
            .unwrap_err();
        assert!(!format!("{error:?}: {error}").contains("fixture-secret"));
        assert!(git.commands.lock().unwrap().is_empty());
        git.replies.lock().unwrap().push_back(RunResult {
            exit_code: 2,
            stdout: b"https://user:fixture-secret@github.com/team/repo\n".into(),
            stderr: b"remote URL contains user:fixture-secret".into(),
            ..RunResult::default()
        });
        let error = check(&git, "https://github.com/team/repo")
            .await
            .unwrap_err();
        assert!(!format!("{error:?}: {error}").contains("fixture-secret"));
        assert_eq!(git.commands.lock().unwrap().len(), 1);
    }
}
