use noko_mesh::sync::validate_sync_mode;
use noko_tasks::WorkspaceSyncMode;

#[test]
fn gitremoteref_unsupported() {
    let error = validate_sync_mode(WorkspaceSyncMode::GitRemoteRef)
        .expect_err("must reject remote references");
    assert_eq!(error.kind(), std::io::ErrorKind::Unsupported);
}

#[test]
fn git_metadata_policy_requires_existing_targets_and_protects_all_paths() {
    use noko_mesh::sync::protect_git_metadata;
    use noko_sandbox::{NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy};
    let root = tempfile::tempdir().expect("tempdir");
    let common = root.path().join("common");
    let checkout = root.path().join("checkout-git");
    std::fs::create_dir(&common).expect("common dir");
    std::fs::create_dir(&checkout).expect("checkout dir");
    let mut policy = SandboxPolicy {
        backend: SandboxBackend::Auto,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: root.path().to_path_buf(),
        read_paths: vec![],
        write_paths: vec![],
        deny_write_paths: vec![],
        credential_paths: vec![],
        environment: Default::default(),
    };
    assert!(protect_git_metadata(&mut policy, &common, &checkout).is_err());
    assert!(policy.deny_write_paths.is_empty());
    for path in [
        common.join("config"),
        common.join("config.worktree"),
        checkout.join("config"),
    ] {
        std::fs::write(path, "").expect("metadata file");
    }
    for path in [common.join("hooks"), common.join("info")] {
        std::fs::create_dir(path).expect("metadata directory");
    }
    protect_git_metadata(&mut policy, &common, &checkout).expect("protection paths");
    assert_eq!(policy.deny_write_paths.len(), 5);
    for path in [
        common.join("config"),
        common.join("config.worktree"),
        common.join("hooks"),
        common.join("info"),
        checkout.join("config"),
    ] {
        assert!(policy.deny_write_paths.contains(&path));
    }
    protect_git_metadata(&mut policy, &common, &checkout).expect("idempotent protection");
    assert_eq!(policy.deny_write_paths.len(), 5);
}

fn plan(
    workspace: noko_orchestrator::caps::WorkspaceSnapshot,
) -> noko_orchestrator::caps::ResolvedLaunchPlan {
    use noko_orchestrator::caps::{
        Executor, LaunchDigest, ResolvedLaunchPlan, WorkflowCaps, WorkflowOrigin,
    };
    ResolvedLaunchPlan {
        payloads: Default::default(),
        drone_id: uuid::Uuid::now_v7().try_into().unwrap(),
        attempt: 1_u64.try_into().unwrap(),
        topic: "topic:test".parse().unwrap(),
        origin: WorkflowOrigin::Registered,
        definition: serde_json::json!({}),
        definition_sha256: "0".repeat(64),
        params: serde_json::json!({}),
        caps: WorkflowCaps::default(),
        static_valid: true,
        policy_satisfied: true,
        effective_policy: Default::default(),
        workspace,
        executor: Executor::Local,
        previous_outputs: vec![],
        digest: LaunchDigest("0".repeat(64)),
    }
}

fn exporter(root: &std::path::Path) -> noko_mesh::sync::BundleExporter {
    use noko_sandbox::{
        HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy,
    };
    let repository = root.join("repo");
    let staging = root.join("stage");
    noko_mesh::sync::BundleExporter {
        git: "/usr/bin/git".into(),
        repository: repository.clone(),
        staging: staging.clone(),
        policy: SandboxPolicy {
            backend: SandboxBackend::Container,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: repository.clone(),
            read_paths: vec![repository],
            write_paths: vec![staging],
            deny_write_paths: vec![],
            credential_paths: vec![],
            environment: Default::default(),
        },
        host: HostPaths {
            app_root: root.into(),
            owner_home: root.into(),
            state_dir: root.into(),
        },
        deny_globs: vec![],
        max_workspace_bytes: 256 * 1024 * 1024,
    }
}

#[tokio::test]
async fn exporter_presynced_base_and_remote_rejection() {
    use noko_mesh::delegate_main::WorkspaceExporter;
    use noko_orchestrator::caps::WorkspaceSnapshot;
    let fixture = GitFixture::new();
    let mut exporter = fixture.exporter();
    exporter.max_workspace_bytes = 1;
    let base = fixture.base.clone();
    let synced = plan(WorkspaceSnapshot::Remote {
        mode: WorkspaceSyncMode::PreSyncedCheckout,
        base_commit: base.clone(),
    });
    let output = exporter.export(&synced).await.unwrap();
    assert_eq!(
        output.spec.mode,
        noko_mesh::rpc::WorkspaceMode::PreSyncedCheckout
    );
    assert!(output.bundle_path.is_none());
    let remote = plan(WorkspaceSnapshot::Remote {
        mode: WorkspaceSyncMode::GitRemoteRef,
        base_commit: base,
    });
    assert_eq!(
        exporter.export(&remote).await.err().unwrap().kind(),
        std::io::ErrorKind::Unsupported
    );
}

#[tokio::test]
async fn exporter_rejects_invalid_base_and_insecure_sandbox() {
    use noko_mesh::delegate_main::WorkspaceExporter;
    use noko_orchestrator::caps::WorkspaceSnapshot;
    let dir = tempfile::tempdir().unwrap();
    let exporter = exporter(dir.path());
    std::fs::create_dir_all(&exporter.repository).unwrap();
    let invalid = plan(WorkspaceSnapshot::Remote {
        mode: WorkspaceSyncMode::GitBundleDelta,
        base_commit: "HEAD".into(),
    });
    assert_eq!(
        exporter.export(&invalid).await.err().unwrap().kind(),
        std::io::ErrorKind::InvalidInput
    );
    let valid = plan(WorkspaceSnapshot::Remote {
        mode: WorkspaceSyncMode::GitBundleDelta,
        base_commit: "a".repeat(40),
    });
    assert_eq!(
        exporter.export(&valid).await.err().unwrap().kind(),
        std::io::ErrorKind::Unsupported
    );
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn protected_git_metadata_denies_drone_writes_and_allows_commit() {
    use noko_mesh::sync::run_metadata_protected;
    use noko_procrun::CommandSpec;
    use noko_sandbox::{
        HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy,
    };
    use std::{fs, path::Path, process::Command};

    fn git(dir: &Path, args: &[&str]) {
        let output = Command::new("/usr/bin/git")
            .current_dir(dir)
            .args(["-c", "core.hooksPath=/dev/null"])
            .args(args)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }

    let temp = tempfile::tempdir_in("/tmp").unwrap();
    let root = temp.path().canonicalize().unwrap();
    let repo = root.join("repo");
    let work = root.join("work");
    let app = root.join("app");
    let owner = root.join("owner");
    let state = root.join("state");
    for dir in [&repo, &app, &owner, &state] {
        fs::create_dir(dir).unwrap();
    }
    git(&repo, &["init"]);
    fs::write(repo.join("tracked"), "base\n").unwrap();
    git(&repo, &["add", "tracked"]);
    git(
        &repo,
        &[
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-m",
            "base",
        ],
    );
    git(
        &repo,
        &[
            "worktree",
            "add",
            "-b",
            "drone-test",
            work.to_str().unwrap(),
            "HEAD",
        ],
    );
    let common = repo.join(".git");
    let checkout_git = root.join("checkout-git");
    fs::create_dir(&checkout_git).unwrap();
    fs::write(checkout_git.join("config"), "").unwrap();
    fs::write(common.join("config.worktree"), "").unwrap();
    let output = Command::new("/usr/bin/xcrun")
        .args(["--find", "git"])
        .output()
        .unwrap();
    assert!(output.status.success());
    let git_bin = std::path::PathBuf::from(String::from_utf8(output.stdout).unwrap().trim());
    let developer = git_bin
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .to_path_buf();
    let policy = SandboxPolicy {
        backend: SandboxBackend::Seatbelt,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: work.clone(),
        read_paths: vec![repo.clone(), developer],
        write_paths: vec![common.clone(), checkout_git.clone()],
        deny_write_paths: vec![],
        credential_paths: vec![],
        environment: Default::default(),
    };
    let host = HostPaths {
        app_root: app,
        owner_home: owner,
        state_dir: state,
    };
    let targets = [
        common.join("config"),
        common.join("config.worktree"),
        common.join("hooks/blocked"),
        common.join("info/blocked"),
        checkout_git.join("config"),
    ];
    for path in &targets {
        let mut command = CommandSpec::new("/usr/bin/touch");
        command.args.push(path.to_string_lossy().into_owned());
        let result = noko_sandbox::run_seatbelt(
            &policy,
            &host,
            command,
            &noko_procrun::SystemProcessRunner,
            tokio_util::sync::CancellationToken::new(),
        )
        .await
        .unwrap();
        assert_eq!(result.exit_code, 0, "positive control: {}", path.display());
    }
    for path in [&targets[2], &targets[3]] {
        fs::remove_file(path).unwrap();
    }
    for path in targets {
        let mut command = CommandSpec::new("/usr/bin/touch");
        command.args.push(path.to_string_lossy().into_owned());
        let result = run_metadata_protected(&policy, &host, &common, &checkout_git, command)
            .await
            .unwrap();
        assert_ne!(result.exit_code, 0, "{}", path.display());
    }
    fs::write(work.join("tracked"), "changed\n").unwrap();
    for args in [
        vec!["add", "tracked"],
        vec![
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "-c",
            "core.hooksPath=/dev/null",
            "commit",
            "-m",
            "drone",
        ],
    ] {
        let mut command = CommandSpec::new(&git_bin);
        command.args = args.into_iter().map(str::to_owned).collect();
        let result = run_metadata_protected(&policy, &host, &common, &checkout_git, command)
            .await
            .unwrap();
        assert_eq!(
            result.exit_code,
            0,
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
    }
}

struct GitFixture {
    _temp: tempfile::TempDir,
    root: std::path::PathBuf,
    repo: std::path::PathBuf,
    base: String,
}

impl GitFixture {
    fn new() -> Self {
        let temp = tempfile::tempdir_in("/tmp").unwrap();
        let root = temp.path().canonicalize().unwrap();
        let repo = root.join("repo");
        std::fs::create_dir(&repo).unwrap();
        git_command(&repo, &["init"]);
        std::fs::write(repo.join("tracked"), "base\n").unwrap();
        std::fs::write(repo.join(".env.secret"), "old-secret\n").unwrap();
        std::fs::write(repo.join("denied.txt"), "old-denied\n").unwrap();
        git_command(&repo, &["add", "."]);
        git_command(
            &repo,
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "commit",
                "-m",
                "base",
            ],
        );
        let base = git_command(&repo, &["rev-parse", "HEAD"]).trim().to_owned();
        Self {
            _temp: temp,
            root,
            repo,
            base,
        }
    }

    fn plan(&self) -> noko_orchestrator::caps::ResolvedLaunchPlan {
        let mut launch = plan(noko_orchestrator::caps::WorkspaceSnapshot::Worktree {
            path: self.repo.clone(),
            branch: "fixture".into(),
            base_commit: self.base.clone(),
        });
        launch.drone_id = uuid::Uuid::parse_str(TASK).unwrap().try_into().unwrap();
        launch
    }

    fn exporter(&self) -> noko_mesh::sync::BundleExporter {
        let mut export = exporter(&self.root);
        std::fs::create_dir_all(&export.staging).unwrap();
        let app = self.root.join("app");
        let owner = self.root.join("owner");
        let state = self.root.join("state");
        for path in [&app, &owner, &state] {
            std::fs::create_dir_all(path).unwrap();
        }
        export.host = noko_sandbox::HostPaths {
            app_root: app,
            owner_home: owner,
            state_dir: state,
        };
        export.policy.backend = noko_sandbox::SandboxBackend::Auto;
        #[cfg(target_os = "macos")]
        {
            let output = std::process::Command::new("/usr/bin/xcrun")
                .args(["--find", "git"])
                .output()
                .unwrap();
            assert!(output.status.success());
            export.git = String::from_utf8(output.stdout).unwrap().trim().into();
            let developer = export
                .git
                .parent()
                .unwrap()
                .parent()
                .unwrap()
                .parent()
                .unwrap();
            export.policy.read_paths.push(developer.to_path_buf());
        }
        export
    }
}

fn git_command(repo: &std::path::Path, args: &[&str]) -> String {
    let output = std::process::Command::new("/usr/bin/git")
        .current_dir(repo)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_TERMINAL_PROMPT", "0")
        .args(["-c", "core.hooksPath=/dev/null"])
        .args(args)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap()
}

#[tokio::test]
async fn workspace_too_large_rejected() {
    use noko_mesh::delegate_main::WorkspaceExporter;
    let fixture = GitFixture::new();
    let mut exporter = fixture.exporter();
    exporter.max_workspace_bytes = 1;
    let error = match exporter.export(&fixture.plan()).await {
        Ok(_) => panic!("bundle exceeding the cap was accepted"),
        Err(error) => error,
    };
    assert!(error.to_string().contains("WorkspaceTooLarge"), "{error}");
}

#[tokio::test]
async fn env_files_never_shipped() {
    use noko_mesh::delegate_main::WorkspaceExporter;
    let fixture = GitFixture::new();
    std::fs::write(fixture.repo.join("tracked"), "changed\n").unwrap();
    std::fs::write(fixture.repo.join(".env.secret"), "new-secret\n").unwrap();
    std::fs::write(fixture.repo.join("denied.txt"), "new-denied\n").unwrap();
    std::fs::write(fixture.repo.join("untracked"), "untracked-secret\n").unwrap();
    let mut exporter = fixture.exporter();
    exporter.deny_globs.push("denied.txt".into());
    let result = exporter.export(&fixture.plan()).await.unwrap();
    assert!(result.spec.has_patch);
    let patch = std::fs::read_to_string(result.patch_path.unwrap()).unwrap();
    assert!(patch.contains("changed"));
    for forbidden in [
        ".env",
        "new-secret",
        "denied.txt",
        "new-denied",
        "untracked",
    ] {
        assert!(!patch.contains(forbidden), "patch contains {forbidden}");
    }
}

const TASK: &str = "018f1111-1111-7111-8111-111111111111";

fn importer(fixture: &GitFixture) -> noko_mesh::sync::BundleImporter {
    let export = fixture.exporter();
    let artifact_dir = fixture.root.join("artifacts");
    std::fs::create_dir_all(&artifact_dir).unwrap();
    noko_mesh::sync::BundleImporter {
        git: export.git,
        app_root: export.host.app_root.clone(),
        artifact_dir,
        checkout: Some(fixture.repo.clone()),
        sccache_dir: None,
        policy: export.policy,
        host: export.host,
    }
}

fn stage_artifact(
    importer: &noko_mesh::sync::BundleImporter,
    path: &std::path::Path,
    purpose: noko_mesh::framing::ArtifactPurpose,
) -> noko_mesh::framing::ArtifactHeader {
    let bytes = std::fs::read(path).unwrap();
    let digest = ring::digest::digest(&ring::digest::SHA256, &bytes);
    let sha256: String = digest.as_ref().iter().map(|b| format!("{b:02x}")).collect();
    std::fs::write(importer.artifact_dir.join(&sha256), &bytes).unwrap();
    noko_mesh::framing::ArtifactHeader {
        purpose,
        task_id: TASK.into(),
        attempt_id: 1,
        sha256,
        byte_len: bytes.len() as u64,
        media_type: "application/octet-stream".into(),
    }
}

async fn prepare_bundle(
    fixture: &GitFixture,
) -> (
    noko_mesh::sync::BundleExporter,
    noko_mesh::sync::BundleImporter,
    std::path::PathBuf,
) {
    use noko_mesh::{
        delegate_main::WorkspaceExporter, delegate_sub::WorkspaceImporter, framing::ArtifactPurpose,
    };
    let exporter = fixture.exporter();
    let result = exporter.export(&fixture.plan()).await.unwrap();
    let importer = importer(fixture);
    let mut headers = vec![stage_artifact(
        &importer,
        result.bundle_path.as_ref().unwrap(),
        ArtifactPurpose::Bundle,
    )];
    if let Some(path) = result.patch_path.as_ref() {
        headers.push(stage_artifact(&importer, path, ArtifactPurpose::Patch));
    }
    let workspace = importer
        .prepare(TASK, 1, &result.spec, &headers)
        .await
        .unwrap();
    (exporter, importer, workspace)
}

fn result_bundle(workspace: &std::path::Path) -> std::path::PathBuf {
    let attempt = workspace.file_name().unwrap().to_str().unwrap();
    workspace
        .with_file_name(format!("{attempt}.meta"))
        .join("result.bundle")
}

fn commit_change(workspace: &std::path::Path) {
    std::fs::write(workspace.join("tracked"), "drone result\n").unwrap();
    git_command(workspace, &["add", "tracked"]);
    git_command(
        workspace,
        &[
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-m",
            "drone",
        ],
    );
}

#[tokio::test]
async fn dirty_patch_applied_on_sub() {
    let fixture = GitFixture::new();
    std::fs::write(fixture.repo.join("tracked"), "local change\n").unwrap();
    let (_, _, workspace) = prepare_bundle(&fixture).await;
    assert_eq!(
        std::fs::read_to_string(workspace.join("tracked")).unwrap(),
        "local change\n"
    );
    assert!(git_command(&workspace, &["diff", "--cached", "--name-only"]).contains("tracked"));
}

#[tokio::test]
async fn bundle_delta_roundtrip_returns_branch() {
    use noko_mesh::delegate_sub::WorkspaceImporter;
    let fixture = GitFixture::new();
    let (_, importer, workspace) = prepare_bundle(&fixture).await;
    assert_eq!(
        workspace,
        fixture
            .root
            .join("app/mesh/workspaces")
            .join(TASK)
            .join("1")
    );
    use std::os::unix::fs::PermissionsExt;
    assert_eq!(
        std::fs::metadata(&workspace).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert_eq!(
        git_command(&workspace, &["branch", "--show-current"]).trim(),
        format!("noko/drone-{TASK}")
    );
    commit_change(&workspace);
    let artifact = importer
        .result_patch(TASK, 1, &workspace)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(artifact.purpose, noko_mesh::framing::ArtifactPurpose::Patch);
    assert!(result_bundle(&workspace).is_file());
    let heads = git_command(
        &fixture.repo,
        &[
            "bundle",
            "list-heads",
            result_bundle(&workspace).to_str().unwrap(),
        ],
    );
    assert!(heads.contains(&format!("refs/heads/noko/drone-{TASK}")));
}

#[tokio::test]
async fn result_artifacts_never_enter_drone_commits() {
    use noko_mesh::{delegate_main::WorkspaceExporter, delegate_sub::WorkspaceImporter};
    use std::os::unix::fs::PermissionsExt;
    let fixture = GitFixture::new();
    let (exporter, importer, workspace) = prepare_bundle(&fixture).await;
    let metadata = result_bundle(&workspace).parent().unwrap().to_path_buf();
    assert_eq!(
        std::fs::metadata(metadata).unwrap().permissions().mode() & 0o777,
        0o700
    );
    for content in ["first", "second"] {
        std::fs::write(workspace.join("tracked"), content).unwrap();
        git_command(&workspace, &["add", "-A"]);
        git_command(
            &workspace,
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "commit",
                "-m",
                content,
            ],
        );
        importer
            .result_patch(TASK, 1, &workspace)
            .await
            .unwrap()
            .unwrap();
    }
    exporter
        .import_result(TASK, &result_bundle(&workspace))
        .await
        .unwrap();
    let tree = git_command(
        &fixture.repo,
        &[
            "ls-tree",
            "-r",
            "--name-only",
            &format!("refs/noko/drones/{TASK}"),
        ],
    );
    assert!(
        !tree
            .lines()
            .any(|name| name == ".noko-base" || name == "result.bundle"),
        "{tree}"
    );
}

#[tokio::test]
async fn repeated_export_recovers_partial_stage() {
    use noko_mesh::delegate_main::WorkspaceExporter;
    let fixture = GitFixture::new();
    let exporter = fixture.exporter();
    let plan = fixture.plan();
    let first = exporter.export(&plan).await.unwrap();
    let bundle = first.bundle_path.unwrap();
    assert!(bundle.is_file());
    let second = exporter.export(&plan).await.unwrap();
    assert!(second.bundle_path.unwrap().is_file());
    std::fs::remove_file(&bundle).unwrap();
    let recovered = exporter.export(&plan).await.unwrap();
    assert!(recovered.bundle_path.unwrap().is_file());
}

#[tokio::test]
async fn result_patch_without_commits_returns_none() {
    use noko_mesh::delegate_sub::WorkspaceImporter;
    let fixture = GitFixture::new();
    let (_, importer, workspace) = prepare_bundle(&fixture).await;
    assert!(
        importer
            .result_patch(TASK, 1, &workspace)
            .await
            .unwrap()
            .is_none()
    );
}

#[tokio::test]
async fn result_import_isolated_ref_namespace() {
    use noko_mesh::{delegate_main::WorkspaceExporter, delegate_sub::WorkspaceImporter};
    let fixture = GitFixture::new();
    let original_head = git_command(&fixture.repo, &["rev-parse", "HEAD"]);
    let (exporter, importer, workspace) = prepare_bundle(&fixture).await;
    commit_change(&workspace);
    importer
        .result_patch(TASK, 1, &workspace)
        .await
        .unwrap()
        .unwrap();
    exporter
        .import_result(TASK, &result_bundle(&workspace))
        .await
        .unwrap();
    assert_eq!(
        git_command(&fixture.repo, &["rev-parse", "HEAD"]),
        original_head
    );
    let imported = git_command(
        &fixture.repo,
        &["rev-parse", &format!("refs/noko/drones/{TASK}")],
    );
    assert_eq!(imported, git_command(&workspace, &["rev-parse", "HEAD"]));
    assert_eq!(
        std::fs::read_to_string(fixture.repo.join("tracked")).unwrap(),
        "base\n"
    );
}

#[tokio::test]
async fn hooks_never_executed_on_sub_or_main_import() {
    use noko_mesh::{
        delegate_main::WorkspaceExporter,
        delegate_sub::WorkspaceImporter,
        rpc::{WorkspaceMode, WorkspaceSpec},
    };
    use std::{os::unix::fs::PermissionsExt, process::Command};

    let fixture = GitFixture::new();
    // The sandbox permits writes to objects, so a hook can create this marker.
    let sentinel = fixture.repo.join(".git/objects/hook-ran");
    let hooks = fixture.repo.join(".git/hooks");
    let install_hook = |name: &str| {
        let path = hooks.join(name);
        std::fs::write(
            &path,
            format!("#!/bin/sh\ntouch '{}'\n", sentinel.display()),
        )
        .unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    };
    let unhardened_git = |args: &[&str]| {
        let output = Command::new("/usr/bin/git")
            .current_dir(&fixture.repo)
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_TERMINAL_PROMPT", "0")
            .arg("-c")
            .arg(format!("core.hooksPath={}", hooks.display()))
            .args(args)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    };

    install_hook("post-checkout");
    let control = fixture.root.join("control-worktree");
    unhardened_git(&[
        "worktree",
        "add",
        "-b",
        "control",
        control.to_str().unwrap(),
        &fixture.base,
    ]);
    assert!(
        sentinel.exists(),
        "unhardened worktree add must execute post-checkout"
    );
    std::fs::remove_file(&sentinel).unwrap();
    git_command(
        &fixture.repo,
        &["worktree", "remove", control.to_str().unwrap()],
    );

    let importer = importer(&fixture);
    let spec = WorkspaceSpec {
        mode: WorkspaceMode::PreSyncedCheckout,
        base_commit: Some(fixture.base.clone()),
        has_patch: false,
    };
    let workspace = importer.prepare(TASK, 1, &spec, &[]).await.unwrap();
    assert!(
        !sentinel.exists(),
        "hardened worktree add executed post-checkout"
    );
    std::fs::remove_file(hooks.join("post-checkout")).unwrap();
    commit_change(&workspace);
    importer
        .result_patch(TASK, 1, &workspace)
        .await
        .unwrap()
        .unwrap();

    install_hook("reference-transaction");
    let bundle = result_bundle(&workspace);
    unhardened_git(&[
        "fetch",
        bundle.to_str().unwrap(),
        &format!("noko/drone-{TASK}:refs/noko/control/{TASK}"),
    ]);
    assert!(
        sentinel.exists(),
        "unhardened fetch must execute reference-transaction"
    );
    std::fs::remove_file(&sentinel).unwrap();
    fixture
        .exporter()
        .import_result(TASK, &bundle)
        .await
        .unwrap();
    assert!(
        !sentinel.exists(),
        "hardened fetch executed reference-transaction"
    );
}

#[tokio::test]
async fn presynced_missing_base_commit_rejected() {
    use noko_mesh::{
        delegate_sub::WorkspaceImporter,
        rpc::{WorkspaceMode, WorkspaceSpec},
    };
    let fixture = GitFixture::new();
    let importer = importer(&fixture);
    let spec = WorkspaceSpec {
        mode: WorkspaceMode::PreSyncedCheckout,
        base_commit: Some("a".repeat(40)),
        has_patch: false,
    };
    let error = importer.prepare(TASK, 1, &spec, &[]).await.unwrap_err();
    assert!(error.to_string().contains("MissingBaseCommit"), "{error}");
}

#[tokio::test]
async fn presynced_uses_worktree_not_checkout() {
    use noko_mesh::{
        delegate_sub::WorkspaceImporter,
        rpc::{WorkspaceMode, WorkspaceSpec},
    };
    let fixture = GitFixture::new();
    let importer = importer(&fixture);
    let spec = WorkspaceSpec {
        mode: WorkspaceMode::PreSyncedCheckout,
        base_commit: Some(fixture.base.clone()),
        has_patch: false,
    };
    let workspace = importer.prepare(TASK, 1, &spec, &[]).await.unwrap();
    assert_ne!(workspace, fixture.repo);
    assert!(workspace.join(".git").is_file());
    assert_eq!(
        git_command(&workspace, &["rev-parse", "HEAD"]).trim(),
        fixture.base
    );
    std::fs::write(workspace.join("tracked"), "sub change\n").unwrap();
    assert_eq!(
        std::fs::read_to_string(fixture.repo.join("tracked")).unwrap(),
        "base\n"
    );
}

#[tokio::test]
async fn mesh_task_id_uses_drone_uuid_for_result_branch() {
    use noko_mesh::{
        delegate_main::WorkspaceExporter, delegate_sub::WorkspaceImporter, framing::ArtifactPurpose,
    };
    let fixture = GitFixture::new();
    let task = format!("origin/{TASK}");
    let exporter = fixture.exporter();
    let exported = exporter.export(&fixture.plan()).await.unwrap();
    let importer = importer(&fixture);
    let mut bundle = stage_artifact(
        &importer,
        exported.bundle_path.as_ref().unwrap(),
        ArtifactPurpose::Bundle,
    );
    bundle.task_id = task.clone();
    let workspace = importer
        .prepare(&task, 1, &exported.spec, &[bundle])
        .await
        .unwrap();
    let id = TASK;
    assert_eq!(
        git_command(&workspace, &["branch", "--show-current"]).trim(),
        format!("noko/drone-{id}")
    );
    commit_change(&workspace);
    importer
        .result_patch(&task, 1, &workspace)
        .await
        .unwrap()
        .unwrap();
    exporter
        .import_result(&task, &result_bundle(&workspace))
        .await
        .unwrap();
    assert_eq!(
        git_command(
            &fixture.repo,
            &["rev-parse", &format!("refs/noko/drones/{id}")]
        ),
        git_command(&workspace, &["rev-parse", "HEAD"])
    );
}

#[tokio::test]
async fn presynced_result_bundle_contains_drone_commit() {
    use noko_mesh::{
        delegate_main::WorkspaceExporter,
        delegate_sub::WorkspaceImporter,
        rpc::{WorkspaceMode, WorkspaceSpec},
    };
    let fixture = GitFixture::new();
    let importer = importer(&fixture);
    let spec = WorkspaceSpec {
        mode: WorkspaceMode::PreSyncedCheckout,
        base_commit: Some(fixture.base.clone()),
        has_patch: false,
    };
    let workspace = importer.prepare(TASK, 1, &spec, &[]).await.unwrap();
    commit_change(&workspace);
    let artifact = importer
        .result_patch(TASK, 1, &workspace)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(artifact.purpose, noko_mesh::framing::ArtifactPurpose::Patch);
    fixture
        .exporter()
        .import_result(TASK, &result_bundle(&workspace))
        .await
        .unwrap();
    assert_eq!(
        git_command(
            &fixture.repo,
            &["rev-parse", &format!("refs/noko/drones/{TASK}")]
        ),
        git_command(&workspace, &["rev-parse", "HEAD"])
    );
}

#[path = "sync_hardening/mod.rs"]
mod hardening;

#[tokio::test]
async fn presynced_retry_removes_stale_attempt_metadata() {
    use noko_mesh::{
        delegate_sub::WorkspaceImporter,
        rpc::{WorkspaceMode, WorkspaceSpec},
    };
    let fixture = GitFixture::new();
    let importer = importer(&fixture);
    let spec = WorkspaceSpec {
        mode: WorkspaceMode::PreSyncedCheckout,
        base_commit: Some(fixture.base.clone()),
        has_patch: false,
    };
    let first = importer.prepare(TASK, 1, &spec, &[]).await.unwrap();
    let metadata = first.with_file_name("1.meta");
    assert!(metadata.exists());
    let second = importer.prepare(TASK, 2, &spec, &[]).await.unwrap();
    assert!(!first.exists());
    assert!(!metadata.exists());
    assert!(second.with_file_name("2.meta").exists());
}
