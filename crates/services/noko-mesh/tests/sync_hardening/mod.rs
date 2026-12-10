use super::*;

#[tokio::test]
async fn export_preserves_commits_after_base() {
    use noko_mesh::delegate_main::WorkspaceExporter;
    let fixture = GitFixture::new();
    std::fs::write(fixture.repo.join("tracked"), "committed after base\n").unwrap();
    git_command(&fixture.repo, &["add", "tracked"]);
    git_command(
        &fixture.repo,
        &[
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-m",
            "after base",
        ],
    );
    let exported = fixture.exporter().export(&fixture.plan()).await.unwrap();
    let patch = std::fs::read_to_string(exported.patch_path.unwrap()).unwrap();
    assert!(patch.contains("+committed after base"));
}

#[tokio::test]
async fn presynced_retry_removes_previous_attempt() {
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
    let second = importer.prepare(TASK, 2, &spec, &[]).await.unwrap();
    assert!(!first.exists());
    assert!(second.join(".git").is_file());
}

#[tokio::test]
async fn presynced_retry_cleans_unregistered_attempt_and_missing_base() {
    use noko_mesh::{
        delegate_sub::WorkspaceImporter,
        rpc::{WorkspaceMode, WorkspaceSpec},
    };
    let fixture = GitFixture::new();
    let importer = importer(&fixture);
    let attempts = importer.app_root.join("mesh/workspaces").join(TASK);
    let missing = WorkspaceSpec {
        mode: WorkspaceMode::PreSyncedCheckout,
        base_commit: Some("a".repeat(40)),
        has_patch: false,
    };
    let error = importer.prepare(TASK, 1, &missing, &[]).await.unwrap_err();
    assert!(error.to_string().contains("MissingBaseCommit"));
    assert!(!attempts.join("1").exists());
    std::fs::create_dir_all(attempts.join("1")).unwrap();
    let spec = WorkspaceSpec {
        base_commit: Some(fixture.base.clone()),
        ..missing
    };
    let next = importer.prepare(TASK, 2, &spec, &[]).await.unwrap();
    assert!(!attempts.join("1").exists());
    assert!(next.join(".git").is_file());
}

#[tokio::test]
async fn presynced_retry_removes_branch_without_worktree_directory() {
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
    std::fs::remove_dir_all(first).unwrap();
    let next = importer.prepare(TASK, 2, &spec, &[]).await.unwrap();
    assert!(next.join(".git").is_file());
}

#[tokio::test]
async fn presynced_accepts_linked_checkout() {
    use noko_mesh::{
        delegate_sub::WorkspaceImporter,
        rpc::{WorkspaceMode, WorkspaceSpec},
    };
    let fixture = GitFixture::new();
    let linked = fixture.root.join("linked");
    git_command(
        &fixture.repo,
        &[
            "worktree",
            "add",
            "-b",
            "linked",
            linked.to_str().unwrap(),
            &fixture.base,
        ],
    );
    let mut importer = importer(&fixture);
    importer.checkout = Some(linked);
    let spec = WorkspaceSpec {
        mode: WorkspaceMode::PreSyncedCheckout,
        base_commit: Some(fixture.base.clone()),
        has_patch: false,
    };
    assert!(
        importer
            .prepare(TASK, 1, &spec, &[])
            .await
            .unwrap()
            .join(".git")
            .is_file()
    );
}

#[tokio::test]
async fn workspace_artifacts_over_loopback_round_trip() {
    use noko_mesh::{
        delegate_main::WorkspaceExporter,
        delegate_sub::WorkspaceImporter,
        framing::{ArtifactPurpose, MeshLimits},
        handshake::{HandshakeStore, start_node_epoch},
        identity::{BoxFuture, ListenPolicy, StaticPeerResolver},
        rpc::{HelloParams, NodeRole, RpcError, WireMethod},
        transport::{InboundCtx, InboundHandler, MeshConnection},
    };
    use std::{collections::BTreeMap, sync::Arc};
    use tokio::io::AsyncReadExt;

    struct Receiver {
        importer: Arc<noko_mesh::sync::BundleImporter>,
        headers: Arc<tokio::sync::Mutex<Vec<noko_mesh::framing::ArtifactHeader>>>,
    }
    impl InboundHandler for Receiver {
        fn handle(
            &self,
            mut ctx: InboundCtx,
        ) -> BoxFuture<'_, Result<serde_json::Value, RpcError>> {
            Box::pin(async move {
                let mut header: noko_mesh::framing::ArtifactHeader =
                    serde_json::from_value(ctx.params).unwrap();
                let mut bytes = Vec::new();
                ctx.artifact
                    .as_mut()
                    .unwrap()
                    .read_to_end(&mut bytes)
                    .await
                    .unwrap();
                self.importer.stage_artifact(&header, &bytes).unwrap();
                if header.purpose == ArtifactPurpose::Workspace {
                    header.purpose = ArtifactPurpose::Bundle;
                }
                self.headers.lock().await.push(header);
                Ok(serde_json::json!({}))
            })
        }
    }
    let fixture = GitFixture::new();
    std::fs::write(fixture.repo.join("tracked"), "commit after base\n").unwrap();
    git_command(&fixture.repo, &["add", "tracked"]);
    git_command(
        &fixture.repo,
        &[
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-m",
            "later",
        ],
    );
    let exporter = fixture.exporter();
    let exported = exporter.export(&fixture.plan()).await.unwrap();
    let importer = Arc::new(importer(&fixture));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(
            &importer.artifact_dir,
            std::fs::Permissions::from_mode(0o700),
        )
        .unwrap();
    }
    let headers = Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let temp_root = std::env::temp_dir().canonicalize().unwrap();
    let main_dir = tempfile::tempdir_in(&temp_root).unwrap();
    let sub_dir = tempfile::tempdir_in(&temp_root).unwrap();
    let main_guard = start_node_epoch(main_dir.path()).unwrap();
    let _sub_guard = start_node_epoch(sub_dir.path()).unwrap();
    let main_store = HandshakeStore::open(main_dir.path(), NodeRole::Main, "main").unwrap();
    let sub_store = HandshakeStore::open(sub_dir.path(), NodeRole::Sub, "sub").unwrap();
    let main_peer = "main-peer".parse().unwrap();
    let sub_peer = "sub-peer".parse().unwrap();
    main_store
        .enroll_peer("sub", &sub_peer, NodeRole::Sub)
        .unwrap();
    sub_store
        .enroll_peer("main", &main_peer, NodeRole::Main)
        .unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let a = StaticPeerResolver(BTreeMap::from([(addr.ip(), sub_peer)]));
    let b = StaticPeerResolver(BTreeMap::from([(addr.ip(), main_peer)]));
    let (main, sub) = tokio::join!(
        MeshConnection::dial(addr, &a, main_store, MeshLimits::default()),
        MeshConnection::accept(
            &listener,
            ListenPolicy::Loopback,
            &b,
            sub_store,
            MeshLimits::default()
        )
    );
    let (main, sub) = (main.unwrap(), sub.unwrap());
    let recv_importer = importer.clone();
    let recv_headers = headers.clone();
    let sub_conn = sub.clone();
    let server = tokio::spawn(async move {
        sub.serve_inbound(Arc::new(Receiver {
            importer: recv_importer,
            headers: recv_headers,
        }))
        .await
    });
    main.request(
        WireMethod::AgentHello,
        serde_json::to_value(HelloParams {
            protocol_versions: vec![2],
            env_id: "main".into(),
            bot_id: main_guard.bot_id.clone(),
            epoch: main_guard.epoch,
            role: NodeRole::Main,
        })
        .unwrap(),
    )
    .await
    .unwrap();
    let task = format!("main/{TASK}");
    for (path, purpose) in [
        (
            exported.bundle_path.as_ref().unwrap(),
            ArtifactPurpose::Workspace,
        ),
        (
            exported.patch_path.as_ref().unwrap(),
            ArtifactPurpose::Patch,
        ),
    ] {
        let bytes = std::fs::read(path).unwrap();
        let sha256 = ring::digest::digest(&ring::digest::SHA256, &bytes)
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        let header = noko_mesh::framing::ArtifactHeader {
            purpose,
            task_id: task.clone(),
            attempt_id: 1,
            sha256,
            byte_len: bytes.len() as u64,
            media_type: "application/octet-stream".into(),
        };
        let mut stream = main.open_artifact(&header).await.unwrap();
        stream.write_all(&bytes).await.unwrap();
        stream.finish().await.unwrap();
    }
    let workspace = importer
        .prepare(&task, 1, &exported.spec, &headers.lock().await)
        .await
        .unwrap();
    assert_eq!(
        std::fs::read_to_string(workspace.join("tracked")).unwrap(),
        "commit after base\n"
    );
    commit_change(&workspace);
    let result_header = importer
        .result_patch(&task, 1, &workspace)
        .await
        .unwrap()
        .unwrap();
    let result_path = result_bundle(&workspace);
    let result_bytes = std::fs::read(&result_path).unwrap();
    let main_importer = importer.clone();
    let main_headers = headers.clone();
    let main_server_conn = main.clone();
    let main_server = tokio::spawn(async move {
        main_server_conn
            .serve_inbound(Arc::new(Receiver {
                importer: main_importer,
                headers: main_headers,
            }))
            .await
    });
    let mut stream = sub_conn.open_artifact(&result_header).await.unwrap();
    stream.write_all(&result_bytes).await.unwrap();
    stream.finish().await.unwrap();
    exporter
        .import_result(&task, &importer.artifact_dir.join(&result_header.sha256))
        .await
        .unwrap();
    assert_eq!(
        git_command(
            &fixture.repo,
            &["rev-parse", &format!("refs/noko/drones/{TASK}")]
        ),
        git_command(&workspace, &["rev-parse", "HEAD"])
    );
    server.abort();
    main_server.abort();
    let _ = server.await;
    let _ = main_server.await;
}
