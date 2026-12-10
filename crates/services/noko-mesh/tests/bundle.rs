use noko_mesh::{
    bundle::{ArtifactBinding, BundleCache, WorkflowBundle, effective_sub_policy, receive_bundle},
    framing::{ArtifactHeader, ArtifactPurpose},
    rpc::NodeRole,
};
use noko_tasks::TopicSandboxCeiling;
use serde_json::json;
use std::{
    collections::BTreeMap,
    sync::atomic::{AtomicUsize, Ordering},
};

fn bundle() -> WorkflowBundle {
    WorkflowBundle {
        workflow: json!({"id":"turn-generate-workflow","nodes":[{"id":"agent","kind":"agent","agentSandbox":"read-only","prompt":"{{variables.prompt}}","agentToolPolicy":{"preset":"none"}}]}),
        payloads: BTreeMap::new(),
    }
}
fn header(bytes: &[u8], digest: String) -> ArtifactHeader {
    ArtifactHeader {
        purpose: ArtifactPurpose::Bundle,
        task_id: "task".into(),
        attempt_id: 1,
        sha256: digest,
        byte_len: bytes.len() as u64,
        media_type: "application/json".into(),
    }
}
fn binding(digest: String) -> ArtifactBinding {
    ArtifactBinding {
        digest,
        peer: "peer".into(),
        epoch: 1,
        topic: "topic".into(),
        task: "task".into(),
        attempt: 1,
    }
}
fn dir() -> tempfile::TempDir {
    tempfile::tempdir_in(
        std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../target")
            .canonicalize()
            .unwrap(),
    )
    .unwrap()
}

struct StagingReader<'a> {
    bytes: &'a [u8],
    app_root: &'a std::path::Path,
    observed: bool,
}

impl tokio::io::AsyncRead for StagingReader<'_> {
    fn poll_read(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        let has_temp = |path: &std::path::Path| {
            std::fs::read_dir(path).unwrap().any(|entry| {
                entry
                    .unwrap()
                    .file_name()
                    .to_string_lossy()
                    .starts_with(".noko-artifact-")
            })
        };
        assert!(!has_temp(self.app_root));
        assert!(has_temp(&self.app_root.join("mesh/staging/task/1")));
        self.observed = true;
        tokio::io::AsyncRead::poll_read(std::pin::Pin::new(&mut self.bytes), cx, buf)
    }
}

#[tokio::test]
async fn bundle_published_only_after_digest_verified() {
    let dir = dir();
    let bundle = bundle();
    let bytes = bundle.canonical_bytes().unwrap();
    let hash = bundle.digest().unwrap();
    let header = header(&bytes, hash.clone());
    let binding = binding(hash.clone());
    let cache = BundleCache::open(dir.path()).unwrap();
    let mut reader = StagingReader {
        bytes: &bytes,
        app_root: dir.path(),
        observed: false,
    };
    receive_bundle(
        &mut reader,
        dir.path(),
        &header,
        binding.clone(),
        NodeRole::Main,
        NodeRole::Sub,
        || true,
        &cache,
    )
    .await
    .unwrap();
    assert!(reader.observed);
    assert!(!std::fs::read_dir(dir.path()).unwrap().any(|entry| {
        entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with(".noko-artifact-")
    }));
    assert_eq!(
        std::fs::read(dir.path().join(format!("mesh/bundles/{hash}.json"))).unwrap(),
        bytes
    );
    assert!(cache.published_binding_matches(&binding));
}
#[tokio::test]
async fn binding_survives_cache_reopen() {
    let dir = dir();
    let bytes = bundle().canonical_bytes().unwrap();
    let binding = binding(bundle().digest().unwrap());
    let cache = BundleCache::open(dir.path()).unwrap();
    receive_bundle(
        &mut &bytes[..],
        dir.path(),
        &header(&bytes, binding.digest.clone()),
        binding.clone(),
        NodeRole::Main,
        NodeRole::Sub,
        || true,
        &cache,
    )
    .await
    .unwrap();
    drop(cache);
    assert!(
        BundleCache::open(dir.path())
            .unwrap()
            .published_binding_matches(&binding)
    );
}
#[tokio::test]
async fn bundle_digest_mismatch_discarded() {
    let dir = dir();
    let bytes = bundle().canonical_bytes().unwrap();
    let hash = "0".repeat(64);
    let cache = BundleCache::open(dir.path()).unwrap();
    let error = receive_bundle(
        &mut &bytes[..],
        dir.path(),
        &header(&bytes, hash.clone()),
        binding(hash.clone()),
        NodeRole::Main,
        NodeRole::Sub,
        || true,
        &cache,
    )
    .await
    .unwrap_err();
    assert_eq!(error.kind(), std::io::ErrorKind::InvalidData);
    assert!(
        !dir.path()
            .join(format!("mesh/bundles/{hash}.json"))
            .exists()
    );
}
#[tokio::test]
async fn bundle_over_cap_rejected() {
    let dir = dir();
    let bytes = b"";
    let hash = "0".repeat(64);
    let mut head = header(bytes, hash.clone());
    head.byte_len = 8 * 1024 * 1024 + 1;
    let error = receive_bundle(
        &mut &bytes[..],
        dir.path(),
        &head,
        binding(hash.clone()),
        NodeRole::Main,
        NodeRole::Sub,
        || true,
        &BundleCache::open(dir.path()).unwrap(),
    )
    .await
    .unwrap_err();
    assert_eq!(error.kind(), std::io::ErrorKind::InvalidData);
    assert!(
        !dir.path()
            .join(format!("mesh/bundles/{hash}.json"))
            .exists()
    );
}
#[tokio::test]
async fn bundle_from_sub_role_rejected() {
    let dir = dir();
    let bytes = bundle().canonical_bytes().unwrap();
    let hash = bundle().digest().unwrap();
    let error = receive_bundle(
        &mut &bytes[..],
        dir.path(),
        &header(&bytes, hash.clone()),
        binding(hash.clone()),
        NodeRole::Sub,
        NodeRole::Sub,
        || true,
        &BundleCache::open(dir.path()).unwrap(),
    )
    .await
    .unwrap_err();
    assert_eq!(error.kind(), std::io::ErrorKind::PermissionDenied);
    assert!(
        !dir.path()
            .join(format!("mesh/bundles/{hash}.json"))
            .exists()
    );
}
#[tokio::test]
async fn stale_epoch_bundle_discarded() {
    let dir = dir();
    let b = bundle();
    let bytes = b.canonical_bytes().unwrap();
    let hash = b.digest().unwrap();
    let calls = AtomicUsize::new(0);
    let error = receive_bundle(
        &mut &bytes[..],
        dir.path(),
        &header(&bytes, hash.clone()),
        binding(hash.clone()),
        NodeRole::Main,
        NodeRole::Sub,
        || calls.fetch_add(1, Ordering::SeqCst) == 0,
        &BundleCache::open(dir.path()).unwrap(),
    )
    .await
    .unwrap_err();
    assert_eq!(error.kind(), std::io::ErrorKind::PermissionDenied);
    assert!(
        !dir.path()
            .join(format!("mesh/bundles/{hash}.json"))
            .exists()
    );
}
#[test]
fn sub_denied_binary_wins_in_effective_policy() {
    let sub = TopicSandboxCeiling {
        denied_executables: vec!["danger".into()],
        ..Default::default()
    };
    let topic = TopicSandboxCeiling {
        allowed_executables: Some(vec!["danger".into(), "safe".into()]),
        ..Default::default()
    };
    let policy = effective_sub_policy(&sub, &topic, &TopicSandboxCeiling::default());
    assert_eq!(policy.allowed_executables, Some(vec!["safe".into()]));
    assert!(policy.denied_executables.contains(&"danger".into()));
}
#[tokio::test]
async fn swapped_bundle_cannot_spawn() {
    let dir = dir();
    let b = bundle();
    let bytes = b.canonical_bytes().unwrap();
    let hash = b.digest().unwrap();
    let original = binding(hash.clone());
    let cache = BundleCache::open(dir.path()).unwrap();
    receive_bundle(
        &mut &bytes[..],
        dir.path(),
        &header(&bytes, hash),
        original.clone(),
        NodeRole::Main,
        NodeRole::Sub,
        || true,
        &cache,
    )
    .await
    .unwrap();
    let mut swapped = original;
    swapped.topic = "other".into();
    assert!(!cache.published_binding_matches(&swapped));
}
#[cfg(unix)]
#[tokio::test]
async fn staging_rejects_symlink_root() {
    let dir = dir();
    std::os::unix::fs::symlink(dir.path(), dir.path().join("link")).unwrap();
    let b = bundle();
    let bytes = b.canonical_bytes().unwrap();
    let hash = b.digest().unwrap();
    assert!(
        receive_bundle(
            &mut &bytes[..],
            &dir.path().join("link"),
            &header(&bytes, hash.clone()),
            binding(hash),
            NodeRole::Main,
            NodeRole::Sub,
            || true,
            &BundleCache::open(dir.path()).unwrap()
        )
        .await
        .is_err()
    );
}
#[test]
fn invalid_payload_name_rejected() {
    let mut b = bundle();
    b.payloads.insert("../secret".into(), "x".into());
    assert!(b.canonical_bytes().is_err());
}

#[test]
fn lean_vector_names_exist_bundle() {
    let lean = include_str!("../../../../formal/NokoSpec/Protocol/MeshDelegation.lean");
    for name in [
        "vector_md_13",
        "vector_md_15",
        "vector_md_16",
        "vector_md_17",
    ] {
        assert!(
            lean.contains(&format!("theorem {name} ")),
            "missing Lean vector {name}"
        );
    }
}

#[test]
fn lean_md_vectors_bundle_publish() {
    // vector_md_13: the Sub's denied binary remains denied.
    sub_denied_binary_wins_in_effective_policy();
    // vector_md_15 and vector_md_16: reject a Sub sender and a bad digest.
    bundle_from_sub_role_rejected();
    bundle_digest_mismatch_discarded();
    // vector_md_17: a verified Main-to-Sub bundle is published and bound.
    bundle_published_only_after_digest_verified();
}

#[tokio::test]
async fn cache_hit_skips_transfer() {
    bundle_loopback(true, false).await;
}

#[tokio::test]
async fn cache_miss_publishes_through_artifact_transport() {
    bundle_loopback(false, false).await;
}

#[tokio::test]
async fn uppercase_bundle_digests_are_normalized_over_loopback() {
    bundle_loopback(false, true).await;
}

async fn bundle_loopback(cached: bool, uppercase: bool) {
    use noko_mesh::{
        bundle::{BundleBinding, RemoteBundles},
        framing::MeshLimits,
        handshake::{HandshakeStore, start_node_epoch},
        identity::{BoxFuture, ListenPolicy, StaticPeerResolver},
        rpc::{HelloParams, RpcError, WireMethod},
        transport::{InboundCtx, InboundHandler, MeshConnection},
    };
    use std::{collections::BTreeMap, sync::Arc};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;
    struct Catalog;
    impl noko_orchestrator::launcher::WorkflowCatalogPort for Catalog {
        fn list(&self) -> Vec<noko_orchestrator::launcher::CatalogEntry> {
            vec![]
        }
        fn load(&self, _: &str) -> Option<(serde_json::Value, String)> {
            None
        }
    }
    struct Handler {
        inner: noko_mesh::bundle::BundleHandler,
        list_calls: AtomicUsize,
        push_calls: AtomicUsize,
        streams: AtomicUsize,
    }
    impl InboundHandler for Handler {
        fn handle(&self, ctx: InboundCtx) -> BoxFuture<'_, Result<serde_json::Value, RpcError>> {
            match ctx.method {
                WireMethod::NodeWorkflowsList => {
                    self.list_calls.fetch_add(1, Ordering::SeqCst);
                }
                WireMethod::WorkflowBundlePush => {
                    self.push_calls.fetch_add(1, Ordering::SeqCst);
                }
                _ => {}
            }
            if ctx.artifact.is_some() {
                self.streams.fetch_add(1, Ordering::SeqCst);
            }
            self.inner.handle(ctx)
        }
    }
    let main_dir = dir();
    let sub_dir = dir();
    let guard = start_node_epoch(main_dir.path()).unwrap();
    let _sub_guard = start_node_epoch(sub_dir.path()).unwrap();
    let main = HandshakeStore::open(main_dir.path(), NodeRole::Main, "main").unwrap();
    let sub = HandshakeStore::open(sub_dir.path(), NodeRole::Sub, "sub").unwrap();
    let main_peer = "main-peer".parse().unwrap();
    let sub_peer = "sub-peer".parse().unwrap();
    main.enroll_peer("sub", &sub_peer, NodeRole::Sub).unwrap();
    sub.enroll_peer("main", &main_peer, NodeRole::Main).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let main_resolver = StaticPeerResolver(BTreeMap::from([(address.ip(), sub_peer)]));
    let sub_resolver = StaticPeerResolver(BTreeMap::from([(address.ip(), main_peer)]));
    let (client, server) = tokio::join!(
        MeshConnection::dial(address, &main_resolver, main.clone(), MeshLimits::default()),
        MeshConnection::accept(
            &listener,
            ListenPolicy::Loopback,
            &sub_resolver,
            sub.clone(),
            MeshLimits::default()
        )
    );
    let client = client.unwrap();
    let server = server.unwrap();
    let cache = Arc::new(BundleCache::open(sub_dir.path()).unwrap());
    let bytes = bundle().canonical_bytes().unwrap();
    let hash = bundle().digest().unwrap();
    if cached {
        let mut prior = binding(hash.clone());
        prior.task = "prior".into();
        let mut prior_header = header(&bytes, hash.clone());
        prior_header.task_id = prior.task.clone();
        receive_bundle(
            &mut &bytes[..],
            sub_dir.path(),
            &prior_header,
            prior,
            NodeRole::Main,
            NodeRole::Sub,
            || true,
            &cache,
        )
        .await
        .unwrap();
    }
    let handler = Arc::new(Handler {
        inner: noko_mesh::bundle::BundleHandler::new(
            sub_dir.path().to_owned(),
            sub.clone(),
            Arc::new(Catalog),
            cache.clone(),
        ),
        list_calls: AtomicUsize::new(0),
        push_calls: AtomicUsize::new(0),
        streams: AtomicUsize::new(0),
    });
    let serving_handler = handler.clone();
    let serving = tokio::spawn(async move { server.serve_inbound(serving_handler).await });
    client
        .request(
            WireMethod::AgentHello,
            serde_json::to_value(HelloParams {
                protocol_versions: vec![2],
                env_id: "main".into(),
                bot_id: guard.bot_id.clone(),
                epoch: guard.epoch,
                role: NodeRole::Main,
            })
            .unwrap(),
        )
        .await
        .unwrap();
    let remote = RemoteBundles::new(guard.epoch);
    let binding = BundleBinding {
        topic: "topic".into(),
        task: "task".into(),
        attempt: 1,
    };
    if uppercase {
        let request = noko_mesh::rpc::BundlePushParams {
            topic_id: "topic".into(),
            task_id: "task".into(),
            attempt_id: 1,
            workflow_id: bundle().workflow["id"].as_str().unwrap().into(),
            content_sha256: hash.to_ascii_uppercase(),
            byte_len: bytes.len() as u64,
            epoch: guard.epoch,
        };
        client
            .request(
                WireMethod::WorkflowBundlePush,
                serde_json::to_value(request).unwrap(),
            )
            .await
            .unwrap();
        let mut stream = client
            .open_stream(noko_mesh::framing::StreamClass::Artifact)
            .await
            .unwrap();
        let raw_header = serde_json::to_vec(&header(&bytes, hash.to_ascii_uppercase())).unwrap();
        noko_mesh::framing::write_frame(
            &mut stream,
            &raw_header,
            tokio::time::Instant::now() + std::time::Duration::from_secs(2),
        )
        .await
        .unwrap();
        stream.write_all(&bytes).await.unwrap();
        stream.shutdown().await.unwrap();
        assert_eq!(stream.read_u8().await.unwrap(), 1);
        assert!(cache.published_binding_matches(&ArtifactBinding {
            digest: hash,
            peer: "main".into(),
            epoch: guard.epoch,
            topic: "topic".into(),
            task: "task".into(),
            attempt: 1,
        }));
        serving.abort();
        let _ = serving.await;
        return;
    }
    if !cached {
        let request = |task: String| noko_mesh::rpc::BundlePushParams {
            topic_id: "topic".into(),
            task_id: task,
            attempt_id: 1,
            workflow_id: bundle().workflow["id"].as_str().unwrap_or("").into(),
            content_sha256: hash.clone(),
            byte_len: bytes.len() as u64,
            epoch: guard.epoch,
        };
        let (other_client, other_server) = tokio::join!(
            MeshConnection::dial(address, &main_resolver, main.clone(), MeshLimits::default()),
            MeshConnection::accept(
                &listener,
                ListenPolicy::Loopback,
                &sub_resolver,
                sub.clone(),
                MeshLimits::default()
            )
        );
        let other_client = other_client.unwrap();
        let other_server = other_server.unwrap();
        let other_handler = handler.clone();
        let other_serving =
            tokio::spawn(async move { other_server.serve_inbound(other_handler).await });
        other_client
            .request(
                WireMethod::AgentHello,
                serde_json::to_value(HelloParams {
                    protocol_versions: vec![2],
                    env_id: "main".into(),
                    bot_id: guard.bot_id.clone(),
                    epoch: guard.epoch,
                    role: NodeRole::Main,
                })
                .unwrap(),
            )
            .await
            .unwrap();
        client
            .request(
                WireMethod::WorkflowBundlePush,
                serde_json::to_value(request("task".into())).unwrap(),
            )
            .await
            .unwrap();
        let mut rogue = other_client
            .open_artifact(&header(&bytes, hash.clone()))
            .await
            .unwrap();
        rogue.write_all(&bytes).await.unwrap();
        assert!(rogue.finish().await.is_err());
        assert!(
            !sub_dir
                .path()
                .join(format!("mesh/bundles/{hash}.json"))
                .exists()
        );
        other_serving.abort();
        let _ = other_serving.await;
        for index in 0..256 {
            let task = if index == 0 {
                "task".into()
            } else {
                format!("pending-{index}")
            };
            let response = client
                .request(
                    WireMethod::WorkflowBundlePush,
                    serde_json::to_value(request(task)).unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(
                serde_json::from_value::<noko_mesh::rpc::BundlePushResult>(response).unwrap(),
                noko_mesh::rpc::BundlePushResult::Staged
            );
        }
        assert!(
            client
                .request(
                    WireMethod::WorkflowBundlePush,
                    serde_json::to_value(request("excess".into())).unwrap()
                )
                .await
                .is_err()
        );
        let response = client
            .request(
                WireMethod::WorkflowBundlePush,
                serde_json::to_value(request("task".into())).unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(
            serde_json::from_value::<noko_mesh::rpc::BundlePushResult>(response).unwrap(),
            noko_mesh::rpc::BundlePushResult::Staged
        );
    }
    assert_eq!(
        remote
            .push_bundle(&client, &binding, &bundle())
            .await
            .unwrap(),
        !cached
    );
    assert!(
        !remote
            .push_bundle(&client, &binding, &bundle())
            .await
            .unwrap()
    );
    assert_eq!(handler.list_calls.load(Ordering::SeqCst), 1);
    assert_eq!(
        handler.push_calls.load(Ordering::SeqCst),
        if cached { 2 } else { 263 }
    );
    assert_eq!(
        handler.streams.load(Ordering::SeqCst),
        if cached { 0 } else { 2 }
    );
    assert!(cache.published_binding_matches(&ArtifactBinding {
        digest: hash,
        peer: "main".into(),
        epoch: guard.epoch,
        topic: "topic".into(),
        task: "task".into(),
        attempt: 1,
    }));
    serving.abort();
    let _ = serving.await;
}

#[tokio::test]
async fn bundle_handler_reports_internal_error_on_cache_failure() {
    use noko_mesh::{
        bundle::BundleHandler,
        framing::StreamClass,
        handshake::{HandshakeStore, start_node_epoch},
        ingress::ConnPhase,
        rpc::{ErrorCode, HelloParams, WireMethod},
        transport::{InboundCtx, InboundHandler},
    };
    use std::sync::Arc;
    struct Catalog;
    impl noko_orchestrator::launcher::WorkflowCatalogPort for Catalog {
        fn list(&self) -> Vec<noko_orchestrator::launcher::CatalogEntry> {
            vec![]
        }
        fn load(&self, _: &str) -> Option<(serde_json::Value, String)> {
            None
        }
    }
    let root = dir();
    let _guard = start_node_epoch(root.path()).unwrap();
    let store = HandshakeStore::open(root.path(), NodeRole::Sub, "sub").unwrap();
    let peer = "main-peer".parse().unwrap();
    store.enroll_peer("main", &peer, NodeRole::Main).unwrap();
    let (session, _) = store
        .handle_hello(
            &ConnPhase::Unauthenticated,
            &peer,
            &HelloParams {
                protocol_versions: vec![2],
                env_id: "main".into(),
                bot_id: "bot".into(),
                epoch: 1,
                role: NodeRole::Main,
            },
        )
        .unwrap();
    let cache = Arc::new(BundleCache::open(root.path()).unwrap());
    let handler = BundleHandler::new(root.path().into(), store, Arc::new(Catalog), cache);
    rusqlite::Connection::open(root.path().join("mesh/mesh.sqlite"))
        .unwrap()
        .execute("DROP TABLE bundle_cache", [])
        .unwrap();
    let error = handler
        .handle(InboundCtx {
            connection_id: uuid::Uuid::now_v7(),
            session,
            class: StreamClass::Control,
            method: WireMethod::NodeWorkflowsList,
            params: json!({}),
            artifact: None,
        })
        .await
        .unwrap_err();
    assert_eq!(error.code, ErrorCode::InternalError.as_i64());
}
