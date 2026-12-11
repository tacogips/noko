use super::super::{LocalGitGrant, LocalGitRequest, git_command};
use super::*;
use std::{os::unix::fs::PermissionsExt, process::Command};

fn listing(entries: &[(&str, &str, &str)]) -> Vec<u8> {
    entries
        .iter()
        .flat_map(|(scope, key, value)| {
            format!("{scope}\0file:/synthetic/config\0{key}\n{value}\0").into_bytes()
        })
        .collect()
}

#[test]
fn only_allowlisted_global_and_system_settings_are_kept() {
    let exec_path = tempfile::tempdir().unwrap();
    let user = UserTransport::parse(
        &listing(&[
            ("system", "credential.helper", ""),
            (
                "global",
                "credential.https://example.invalid.username",
                "synthetic",
            ),
            ("global", "http.sslcainfo", "/synthetic/ca.pem"),
            ("global", "http.sslverify", "false"),
            ("global", "http.extraheader", "Authorization: synthetic"),
            ("global", "http.proxy", "http://proxy.invalid"),
            ("global", "http.cookiefile", "/synthetic/cookies"),
            ("global", "credential.helper", "!echo password=synthetic"),
            ("global", "credential.helper", "store --file /synthetic"),
            ("global", "credential.helper", "/synthetic/helper"),
            ("local", "credential.helper", "store"),
        ]),
        exec_path.path(),
        Path::new("/synthetic/repository"),
    )
    .unwrap();
    assert_eq!(
        user.settings,
        [
            ("credential.helper", ""),
            ("credential.https://example.invalid.username", "synthetic"),
            ("http.sslcainfo", "/synthetic/ca.pem"),
        ]
        .map(|(key, value)| (key.to_owned(), value.to_owned()))
    );
    let rejected = user.rejected_helpers();
    let names: Vec<_> = rejected
        .iter()
        .map(|entry| entry.split_once(": ").unwrap().0)
        .collect();
    assert_eq!(names, ["(a shell command)", "store", "/synthetic/helper"]);
}

#[test]
fn push_urls_are_rewritten_as_git_does() {
    let user = UserTransport::parse(
        &listing(&[
            ("global", "url.ssh://git@example.invalid/.insteadof", "ex:"),
            (
                "global",
                "url.https://example.invalid/.pushinsteadof",
                "ex:",
            ),
        ]),
        Path::new("/"),
        Path::new("/synthetic/repository"),
    )
    .unwrap();
    assert_eq!(
        user.push_url("ex:r.git", false),
        "https://example.invalid/r.git"
    );
    assert_eq!(
        user.push_url("ex:r.git", true),
        "ssh://git@example.invalid/r.git"
    );
    assert_eq!(user.push_url("other:r.git", false), "other:r.git");
}

#[test]
fn settings_from_files_inside_the_repository_are_dropped() {
    let listing = b"global\0file:/synthetic/repository/.gitconfig\0credential.username\nin\0\
        global\0file:included\0credential.username\nrelative\0\
        global\0file:/synthetic/home/.gitconfig\0credential.username\nout\0";
    let user =
        UserTransport::parse(listing, Path::new("/"), Path::new("/synthetic/repository")).unwrap();
    assert_eq!(
        user.settings,
        [("credential.username".to_owned(), "out".to_owned())]
    );
}

#[test]
fn unknown_scope_is_admitted_only_for_the_bundled_configuration() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let exec_path = root.join("usr/libexec/git-core");
    let share = root.join("usr/share/git-core");
    std::fs::create_dir_all(&exec_path).unwrap();
    std::fs::create_dir_all(&share).unwrap();
    let bundled = share.join("gitconfig");
    let other = root.join("other");
    for file in [&bundled, &other] {
        std::fs::write(file, "").unwrap();
        std::fs::set_permissions(file, std::fs::Permissions::from_mode(0o644)).unwrap();
    }
    let parse = |scope: &str, file: &Path| {
        let listing = format!(
            "{scope}\0file:{}\0credential.username\nsynthetic\0",
            file.display()
        );
        UserTransport::parse(
            listing.as_bytes(),
            &exec_path,
            Path::new("/synthetic/repository"),
        )
        .unwrap()
        .settings
        .len()
    };
    assert_eq!(parse("unknown", &bundled), 1);
    assert_eq!(parse("unknown", &other), 0);
    assert_eq!(parse("command", &bundled), 0);
    std::fs::set_permissions(&bundled, std::fs::Permissions::from_mode(0o666)).unwrap();
    assert_eq!(parse("unknown", &bundled), 0);
}

#[test]
fn the_github_cli_needs_a_version_directory_and_external_configuration() {
    let cellar = "/synthetic/Cellar/gh";
    assert!(in_cellar(
        Path::new("/synthetic/Cellar/gh/2.0/bin/gh"),
        cellar
    ));
    for path in [
        "/synthetic/Cellar/gh/bin/gh",
        "/synthetic/Cellar/gh/2.0/extra/bin/gh",
        "/synthetic/Cellar/other/2.0/bin/gh",
    ] {
        assert!(!in_cellar(Path::new(path), cellar), "{path}");
    }
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let repository = root.join("work");
    std::fs::create_dir_all(&repository).unwrap();
    let external = |entries: &[(&str, &Path)]| {
        let environment: Vec<_> = entries
            .iter()
            .map(|(key, path)| ((*key).to_owned(), path.display().to_string()))
            .collect();
        gh_configuration_is_external(&environment, &repository)
    };
    let home = root.join("home");
    assert!(external(&[("HOME", &home)]));
    assert!(!external(&[]));
    assert!(!external(&[("HOME", &repository)]));
    for name in ["GH_CONFIG_DIR", "XDG_CONFIG_HOME"] {
        assert!(!external(&[
            ("HOME", &home),
            (name, &repository.join("config"))
        ]));
    }
    let mut user = UserTransport {
        settings: vec![
            (
                "credential.helper".into(),
                "!/opt/homebrew/bin/gh auth git-credential".into(),
            ),
            ("credential.helper".into(), "store".into()),
        ],
        ..UserTransport::default()
    };
    user.helpers = vec![Helper {
        key: "credential.helper".into(),
        value: user.settings[0].1.clone(),
        rejected: None,
    }];
    user.reject_gh_helpers();
    assert_eq!(user.settings.len(), 1);
    assert_eq!(user.rejected_helpers().len(), 1);
}

/// With no override of the system configuration, Apple git's bundled keychain
/// helper reaches a push. The helper itself is not run.
#[cfg(target_os = "macos")]
#[tokio::test]
async fn the_bundled_keychain_helper_reaches_a_push_process() {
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
    let grant = LocalGitGrant::prepare(LocalGitRequest {
        workflow: "gitfixture",
        working_dir: &work,
        app_root: &root.join("app"),
        environment: vec![
            ("PATH".into(), "/usr/bin:/bin".into()),
            ("HOME".into(), root.join("home").display().to_string()),
        ],
        allow_push: true,
        allow_local_remotes: false,
        test_hooks: None,
    })
    .await
    .unwrap();
    assert!(
        grant.refused_credential_helpers().is_empty(),
        "{:?}",
        grant.refused_credential_helpers()
    );
    // Ask the isolated push process which helpers it would run.
    let mut spec = git_command(
        &grant.git_path,
        &grant.repository,
        &["config", "--get-all", "credential.helper"],
    );
    spec.env.extend(grant.push_environment());
    let helpers = grant
        .live
        .run(spec, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(String::from_utf8(helpers.stdout).unwrap(), "osxkeychain\n");
}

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

/// A global and a system helper, asked through the environment of a push.
/// `credential fill` is local, so no remote is contacted.
#[tokio::test]
async fn a_push_process_reaches_global_and_system_credential_helpers() {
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
        root.join("system"),
        "[credential \"https://example.invalid\"]\n\tusername = synthetic\n",
    )
    .unwrap();
    std::fs::write(
        root.join("home/.gitconfig"),
        // The empty helper resets the list, so that the keychain helper from
        // Apple git's bundled configuration is never run here.
        "[credential]\n\thelper =\n\thelper = store\n[user]\n\tname = Global Person\n\
         [core]\n\thooksPath = /synthetic/hooks\n",
    )
    .unwrap();
    let store = root.join("home/.git-credentials");
    std::fs::write(
        &store,
        "https://synthetic:synthetic-password@example.invalid\n",
    )
    .unwrap();
    std::fs::set_permissions(&store, std::fs::Permissions::from_mode(0o600)).unwrap();
    let text = |path: &str| root.join(path).to_str().unwrap().to_owned();
    let grant = LocalGitGrant::prepare(LocalGitRequest {
        workflow: "gitfixture",
        working_dir: &work,
        app_root: &root.join("app"),
        environment: vec![
            ("PATH".into(), "/usr/bin:/bin".into()),
            ("HOME".into(), text("home")),
            ("GIT_CONFIG_SYSTEM".into(), text("system")),
        ],
        allow_push: true,
        allow_local_remotes: false,
        test_hooks: None,
    })
    .await
    .unwrap();
    assert!(grant.refused_credential_helpers().is_empty());
    let fill = |environment: Vec<(String, String)>| {
        let mut spec = git_command(&grant.git_path, &grant.repository, &["credential", "fill"]);
        spec.env.extend(environment);
        spec.stdin = Some(b"protocol=https\nhost=example.invalid\n\n".to_vec());
        grant.live.run(spec, CancellationToken::new())
    };
    let filled = fill(grant.push_environment()).await.unwrap();
    assert_eq!(filled.exit_code, 0);
    let filled = String::from_utf8(filled.stdout).unwrap();
    assert!(filled.contains("username=synthetic\n"), "{filled}");
    assert!(filled.contains("password=synthetic-password\n"), "{filled}");
    // Without the selected settings the same process has no helper at all.
    let bare = fill(grant.environment.clone()).await.unwrap();
    assert_ne!(bare.exit_code, 0);
    assert!(grant.live.stopped());
    let environment = grant.push_environment().concat_for_test();
    assert!(!environment.contains("hookspath"), "{environment}");
    assert!(!environment.contains("Global Person"), "{environment}");
}

trait Concat {
    fn concat_for_test(&self) -> String;
}

impl Concat for Vec<(String, String)> {
    fn concat_for_test(&self) -> String {
        self.iter().map(|(k, v)| format!("{k}={v}\n")).collect()
    }
}
