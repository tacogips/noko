//! Serve admission integration tests.
use super::{ServeOptions, run};
use crate::composition::Composition;
use noko_tasks::{TaskStore, TopicConfig, TopicId, TopicKind, TopicSandboxCeiling};
use noko_workflow::model::{AutonomousPoolConfig, AutonomousRoleRoute};
use tokio_util::sync::CancellationToken;

#[tokio::test]
async fn serve_rejects_remote_routing_before_starting_bot_host() {
    let home = tempfile::tempdir().unwrap();
    let home = home.path().canonicalize().unwrap();
    let app_root = home.join(".noko/nokoapp");
    noko_fsafe::ensure_private_dir(&app_root, &Default::default()).unwrap();
    std::fs::create_dir_all(home.join(".config/noko")).unwrap();
    std::fs::create_dir_all(home.join(".config/noko")).unwrap();
    noko_fsafe::write_private(
        &home.join(".config/noko/config.toml"),
        b"[autonomousPool]\nenabled = true\n[bots]\nenabled = true\n",
    )
    .unwrap();
    let cwd = home.clone();
    let ctx = Composition::from_parts(
        Default::default(),
        Default::default(),
        home,
        cwd,
        app_root.clone(),
        std::env::current_exe().unwrap(),
    );
    let store = crate::composition::stores::open_tasks(&ctx).unwrap();
    store
        .create_topic(TopicConfig {
            id: TopicId::new("topic:remote").unwrap(),
            kind: TopicKind::General,
            memory_id: "topic-remote".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: Some(AutonomousPoolConfig {
                role_routing: Some(
                    [(
                        "worker".into(),
                        AutonomousRoleRoute {
                            node: Some("remote-node".into()),
                            ..Default::default()
                        },
                    )]
                    .into(),
                ),
                ..Default::default()
            }),
        })
        .unwrap();
    drop(store);
    let error = run(
        &ctx,
        ServeOptions {
            port: 0,
            ..ServeOptions::default()
        },
        CancellationToken::new(),
    )
    .await
    .unwrap_err();
    assert!(error.contains("autonomy configuration error"), "{error}");
    assert!(error.contains("remote roleRouting target"), "{error}");
    assert!(!app_root.join("bot/host.mode").exists());
    assert!(!app_root.join("bot/orchestrator.sqlite").exists());
}

fn git(repo: &std::path::Path, args: &[&str]) {
    let output = std::process::Command::new("/usr/bin/git")
        .current_dir(repo)
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", repo)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_AUTHOR_NAME", "Synthetic")
        .env("GIT_AUTHOR_EMAIL", "author@example.invalid")
        .env("GIT_COMMITTER_NAME", "Synthetic")
        .env("GIT_COMMITTER_EMAIL", "author@example.invalid")
        .args(args)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

fn add_repo_topic(ctx: &Composition, name: &str, enabled: bool) -> noko_tasks::WorkItemId {
    use noko_tasks::{
        CreateWorkItem, KanbanStatus, TaskScheduling, WorkItemKind, WorkspaceSyncMode,
    };
    let repo = ctx.cwd.join(name);
    std::fs::create_dir(&repo).unwrap();
    git(&repo, &["init", "--quiet"]);
    std::fs::write(repo.join("base"), "base\n").unwrap();
    git(&repo, &["add", "base"]);
    git(&repo, &["commit", "--quiet", "-m", "base"]);
    git(&repo, &["branch", &format!("noko/integration/{name}")]);
    let id = TopicId::new(format!("topic:{name}")).unwrap();
    let store = crate::composition::stores::open_tasks(ctx).unwrap();
    store
        .create_topic(TopicConfig {
            id: id.clone(),
            kind: TopicKind::GitRepo {
                root_path: repo,
                default_remote: None,
                sync_mode: WorkspaceSyncMode::PreSyncedCheckout,
            },
            memory_id: format!("topic-{name}"),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: Some(AutonomousPoolConfig {
                enabled: Some(enabled),
                ..Default::default()
            }),
        })
        .unwrap();
    let parent = store
        .create_topic_item(
            CreateWorkItem {
                kind: WorkItemKind::Topic,
                title: name.into(),
                parent: None,
                status: KanbanStatus::Done,
            },
            &id,
        )
        .unwrap();
    let item = store
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: format!("task-{name}"),
            parent: Some(parent.id),
            status: KanbanStatus::Todo,
        })
        .unwrap();
    store
        .configure_task(
            &item.id,
            TaskScheduling {
                topic: id,
                repo_id: name.into(),
                category: "code".into(),
                priority: 1,
                depends_on: vec![],
                conflict_zones: vec!["synthetic".into()],
                approved: true,
                max_attempts: 2,
                max_merge_failures: 2,
            },
        )
        .unwrap();
    item.id
}

#[tokio::test]
async fn serve_starts_enabled_topic_and_joins_on_cancellation() {
    #[cfg(target_os = "macos")]
    let temp = tempfile::Builder::new()
        .prefix("nk-p7-bd9-h1-")
        .tempdir_in("/private/tmp")
        .unwrap();
    #[cfg(not(target_os = "macos"))]
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let home = root.join("home");
    std::fs::create_dir(&home).unwrap();
    let app_root = home.join(".noko/nokoapp");
    noko_fsafe::ensure_private_dir(&app_root, &Default::default()).unwrap();
    std::fs::create_dir_all(home.join(".config/noko")).unwrap();
    noko_fsafe::write_private(
        &home.join(".config/noko/config.toml"),
        b"[autonomousPool]\nenabled = true\n",
    )
    .unwrap();
    let env = [
        ("PATH".into(), "/usr/bin:/bin".into()),
        ("HOME".into(), home.to_string_lossy().into_owned()),
    ]
    .into_iter()
    .collect();
    let ctx = Composition::from_parts(
        Default::default(),
        env,
        home,
        root,
        app_root,
        std::env::current_exe().unwrap(),
    );
    add_repo_topic(&ctx, "enabled", true);
    let disabled = add_repo_topic(&ctx, "disabled", false);
    let store = crate::composition::stores::open_tasks(&ctx).unwrap();
    let autonomy = ctx.app_root.join("autonomy");
    let cancel = CancellationToken::new();
    let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
    let options = ServeOptions {
        ready: Some(ready_tx),
        synthetic_autonomy_hosts: true,
        port: 0,
        ..Default::default()
    };
    let bundle = ctx.cwd.join("synthetic.bundle");
    let child_cancel = cancel.clone();
    let task = tokio::spawn(async move { run(&ctx, options, child_cancel).await });
    let ready = tokio::time::timeout(std::time::Duration::from_secs(20), ready_rx)
        .await
        .expect("serve did not start");
    if ready.is_err() {
        panic!("serve exited before becoming ready: {:?}", task.await);
    }
    tokio::time::timeout(std::time::Duration::from_secs(20), async {
        while !bundle.exists() {
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("enabled topic did not dispatch");
    assert!(autonomy.join("enabled").is_dir());
    assert!(!autonomy.join("disabled").exists());
    assert_eq!(
        store.get_item(&disabled).unwrap().unwrap().status,
        noko_tasks::KanbanStatus::Todo
    );
    cancel.cancel();
    tokio::time::timeout(std::time::Duration::from_secs(20), task)
        .await
        .expect("serve did not shut down")
        .expect("serve task panicked")
        .expect("serve shutdown failed");
}

#[tokio::test]
async fn serve_rejects_enabled_pool_without_hosts_before_bot_lease() {
    let home = tempfile::tempdir().unwrap();
    let home = home.path().canonicalize().unwrap();
    let app_root = home.join(".noko/nokoapp");
    noko_fsafe::ensure_private_dir(&app_root, &Default::default()).unwrap();
    std::fs::create_dir_all(home.join(".config/noko")).unwrap();
    std::fs::create_dir_all(home.join(".config/noko")).unwrap();
    noko_fsafe::write_private(
        &home.join(".config/noko/config.toml"),
        b"[autonomousPool]\nenabled = true\n[bots]\nenabled = true\n",
    )
    .unwrap();
    let cwd = home.clone();
    let ctx = Composition::from_parts(
        Default::default(),
        Default::default(),
        home,
        cwd,
        app_root.clone(),
        std::env::current_exe().unwrap(),
    );
    let store = crate::composition::stores::open_tasks(&ctx).unwrap();
    store
        .create_topic(TopicConfig {
            id: TopicId::new("topic:enabled").unwrap(),
            kind: TopicKind::General,
            memory_id: "topic-enabled".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: Some(AutonomousPoolConfig {
                enabled: Some(true),
                ..Default::default()
            }),
        })
        .unwrap();
    drop(store);
    let error = run(
        &ctx,
        ServeOptions {
            port: 0,
            ..ServeOptions::default()
        },
        CancellationToken::new(),
    )
    .await
    .unwrap_err();
    assert!(
        error
            .contains("AUTONOMY_NOT_AVAILABLE: autonomous pools are not available in this release"),
        "{error}"
    );
    assert!(!app_root.join("bot/orchestrator.sqlite").exists());
    assert!(!app_root.join("bot/host.mode").exists());
}
