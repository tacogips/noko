//! No remote is contacted: admission only reads synthetic configuration.
use super::super::LocalGitRequest;
use super::*;
use std::{os::unix::fs::PermissionsExt, process::Command};

const URL: &str = "https://example.invalid/team/r.git";

fn git(directory: &Path, arguments: &[&str]) {
    let status = Command::new("git")
        .current_dir(directory)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .args(arguments)
        .output()
        .unwrap()
        .status;
    assert!(status.success(), "git {arguments:?}");
}

/// A grant whose global configuration is `config`. The leading empty helper
/// discards the keychain helper of Apple git's bundled configuration.
async fn grant(config: &str) -> (tempfile::TempDir, LocalGitGrant) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    for name in ["work", "home", "app"] {
        std::fs::create_dir(root.join(name)).unwrap();
    }
    std::fs::set_permissions(root.join("app"), std::fs::Permissions::from_mode(0o700)).unwrap();
    let work = root.join("work");
    git(&work, &["init", "--initial-branch=main"]);
    git(&work, &["config", "user.name", "Fixture Author"]);
    git(&work, &["config", "user.email", "fixture@example.invalid"]);
    std::fs::write(
        root.join("home/.gitconfig"),
        format!("[credential]\n\thelper =\n{config}"),
    )
    .unwrap();
    let grant = LocalGitGrant::prepare(LocalGitRequest {
        workflow: "gitfixture",
        working_dir: &work,
        app_root: &root.join("app"),
        environment: vec![
            ("PATH".into(), "/usr/bin:/bin".into()),
            ("HOME".into(), root.join("home").display().to_string()),
            ("GIT_CONFIG_NOSYSTEM".into(), "1".into()),
        ],
        allow_push: true,
        allow_local_remotes: false,
        test_hooks: None,
    })
    .await
    .unwrap();
    (temp, grant)
}

async fn admit(config: &str, url: &str) -> Result<Transport, String> {
    let (_temp, grant) = grant(config).await;
    grant.admit_transport(url, &CancellationToken::new()).await
}

async fn refused(config: &str, url: &str) -> String {
    match admit(config, url).await {
        Ok(_) => panic!("admitted: {config}"),
        Err(reason) => reason,
    }
}

#[tokio::test]
async fn https_requires_a_credential_helper() {
    let reason = refused("", URL).await;
    assert!(
        reason.contains("requires a trusted credential helper"),
        "{reason}"
    );
    assert!(admit("\thelper = store\n", URL).await.is_ok());
    // A helper for another host does not apply.
    let other = "[credential \"https://other.invalid\"]\n\thelper = store\n";
    let reason = refused(other, URL).await;
    assert!(reason.contains("requires a trusted"), "{reason}");
    let own = "[credential \"https://example.invalid\"]\n\thelper = store\n";
    assert!(admit(own, URL).await.is_ok());
}

#[tokio::test]
async fn an_untrusted_helper_refuses_the_push_with_its_path_and_reason() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let helper = root.join("git-credential-synthetic");
    std::fs::write(&helper, "#!/bin/sh\n").unwrap();
    // Writable by others, so it fails trusted-executable admission.
    std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o777)).unwrap();
    let config = format!("\thelper = {}\n\thelper = store\n", helper.display());
    let reason = refused(&config, URL).await;
    assert!(reason.starts_with("git push refused"), "{reason}");
    assert!(reason.contains(helper.to_str().unwrap()), "{reason}");
    assert!(
        reason.contains("fails trusted-executable admission"),
        "{reason}"
    );
    // An empty entry discards it, as git does.
    let reset = format!(
        "\thelper = {}\n\thelper =\n\thelper = store\n",
        helper.display()
    );
    assert!(admit(&reset, URL).await.is_ok());
}

#[tokio::test]
async fn snippets_arguments_and_matching_url_helpers_refuse_the_push() {
    for (config, expected) in [
        (
            "\thelper = \"!echo password=synthetic-secret\"\n",
            "shell command helpers are not run",
        ),
        (
            "\thelper = store --file synthetic-secret\n",
            "helper arguments are not accepted",
        ),
        (
            "\thelper = store\n[credential \"https://example.invalid\"]\n\
             \thelper = \"!echo synthetic-secret\"\n",
            "shell command helpers are not run",
        ),
        (
            "\thelper = store\n[credential \"https://*.invalid\"]\n\
             \thelper = absent-synthetic\n",
            "git-credential-absent-synthetic: cannot be resolved",
        ),
        // A pattern git config cannot match is not assumed harmless.
        (
            "\thelper = store\n[credential \"example.invalid\"]\n\
             \thelper = \"!echo synthetic-secret\"\n",
            "shell command helpers are not run",
        ),
    ] {
        let reason = refused(config, URL).await;
        assert!(reason.contains(expected), "{config}: {reason}");
        assert!(!reason.contains("synthetic-secret"), "{reason}");
    }
    let elsewhere = "\thelper = store\n[credential \"https://other.invalid\"]\n\
         \thelper = \"!echo synthetic-secret\"\n";
    assert!(admit(elsewhere, URL).await.is_ok());
    // SSH does not use credential helpers.
    let snippet = "\thelper = \"!echo synthetic-secret\"\n";
    assert!(admit(snippet, "git@example.invalid:r.git").await.is_ok());
}

#[tokio::test]
async fn ssh_runs_with_rielas_exact_command() {
    const COMMAND: &str =
        "/usr/bin/ssh -F /dev/null -oBatchMode=yes -oPermitLocalCommand=no -oProxyCommand=none";
    let (_temp, grant) = grant("").await;
    for url in [
        "ssh://git@example.invalid/team/r.git",
        "git@example.invalid:team/r.git",
    ] {
        let transport = grant
            .admit_transport(url, &CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(
            transport.arguments,
            ["-c".to_owned(), format!("core.sshCommand={COMMAND}")]
        );
        let ssh: Vec<_> = transport
            .environment
            .iter()
            .filter(|(key, _)| key.starts_with("GIT_SSH"))
            .map(|(key, value)| (key.as_str(), value.as_str()))
            .collect();
        assert_eq!(
            ssh,
            [("GIT_SSH", "/usr/bin/ssh"), ("GIT_SSH_COMMAND", COMMAND)]
        );
    }
}

/// The GitHub CLI is not run; only the selection is checked.
#[tokio::test]
async fn a_github_cli_helper_is_only_used_for_github() {
    let (_temp, mut grant) = grant("").await;
    let gh = "!/opt/homebrew/bin/gh auth git-credential";
    // Stand in for an admitted GitHub CLI, whatever this host has installed.
    grant.transport.helpers = vec![
        Helper {
            key: "credential.helper".into(),
            value: "store".into(),
            rejected: None,
        },
        Helper {
            key: "credential.https://github.com.helper".into(),
            value: gh.into(),
            rejected: None,
        },
    ];
    let cancel = CancellationToken::new();
    let transport = grant
        .admit_transport("https://github.com/team/r.git", &cancel)
        .await
        .unwrap();
    let values: Vec<_> = transport
        .environment
        .iter()
        .filter(|(key, _)| key.starts_with("GIT_CONFIG_VALUE_"))
        .map(|(_, value)| value.as_str())
        .collect();
    assert_eq!(values, ["", gh]);
    grant.transport.helpers[1].key = "credential.helper".into();
    let reason = grant
        .admit_transport(URL, &cancel)
        .await
        .err()
        .expect("refused");
    assert!(reason.contains("only used for github.com"), "{reason}");
}
