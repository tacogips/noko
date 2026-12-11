use noko_mesh::framing::StreamClass;
use noko_mesh::handshake::{HandshakeError, HandshakeStore, start_node_epoch};
use noko_mesh::ids::TailcatPeerId;
use noko_mesh::ingress::{ConnPhase, RpcDispatch, dispatch_rpc};
use noko_mesh::rpc::{HelloParams, NodeRole, WireMethod};

fn peer() -> TailcatPeerId {
    "node-peer".parse().unwrap()
}

fn hello(epoch: u64, bot: &str) -> HelloParams {
    HelloParams {
        protocol_versions: vec![2],
        env_id: "peer-env".into(),
        bot_id: bot.into(),
        epoch,
        role: NodeRole::Sub,
    }
}

#[test]
fn hello_establishes_ready_session() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let _guard = start_node_epoch(dir.path()).unwrap();
    let store = HandshakeStore::open(dir.path(), NodeRole::Main, "local-env").unwrap();
    store
        .enroll_peer("peer-env", &peer(), NodeRole::Sub)
        .unwrap();
    let (phase, result) = store
        .handle_hello(&ConnPhase::Unauthenticated, &peer(), &hello(4, "bot-a"))
        .unwrap();
    assert_eq!(
        phase,
        ConnPhase::Ready {
            version: 2,
            peer_env: "peer-env".into(),
            peer_bot: "bot-a".into(),
            peer_epoch: 4
        }
    );
    assert_eq!(result.version, 2);
    let binding = store.binding("peer-env").unwrap().unwrap();
    assert_eq!(binding.known_epoch, 4);
    assert_eq!(binding.active_bot.as_deref(), Some("bot-a"));
}

#[test]
fn stale_epoch_rejected() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let _guard = start_node_epoch(dir.path()).unwrap();
    let store = HandshakeStore::open(dir.path(), NodeRole::Main, "local-env").unwrap();
    store
        .enroll_peer("peer-env", &peer(), NodeRole::Sub)
        .unwrap();
    store
        .handle_hello(&ConnPhase::Unauthenticated, &peer(), &hello(4, "bot-a"))
        .unwrap();
    assert!(matches!(
        store.handle_hello(&ConnPhase::Unauthenticated, &peer(), &hello(3, "bot-a")),
        Err(HandshakeError::StaleEpoch)
    ));
}

#[test]
fn same_epoch_different_bot_rejected() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let _guard = start_node_epoch(dir.path()).unwrap();
    let store = HandshakeStore::open(dir.path(), NodeRole::Main, "local-env").unwrap();
    store
        .enroll_peer("peer-env", &peer(), NodeRole::Sub)
        .unwrap();
    store
        .handle_hello(&ConnPhase::Unauthenticated, &peer(), &hello(4, "bot-a"))
        .unwrap();
    assert!(matches!(
        store.handle_hello(&ConnPhase::Unauthenticated, &peer(), &hello(4, "bot-b")),
        Err(HandshakeError::ConflictingBotAtEpoch)
    ));
}

#[test]
fn epoch_upgrade_fences_old_session() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let _guard = start_node_epoch(dir.path()).unwrap();
    let store = HandshakeStore::open(dir.path(), NodeRole::Main, "local-env").unwrap();
    store
        .enroll_peer("peer-env", &peer(), NodeRole::Sub)
        .unwrap();
    let (old, _) = store
        .handle_hello(&ConnPhase::Unauthenticated, &peer(), &hello(4, "bot-a"))
        .unwrap();
    store
        .handle_hello(&ConnPhase::Unauthenticated, &peer(), &hello(5, "bot-b"))
        .unwrap();
    let binding = store.binding("peer-env").unwrap().unwrap();
    assert_eq!(
        dispatch_rpc(
            1024,
            &binding,
            &old,
            StreamClass::Control,
            1,
            WireMethod::AgentHeartbeat
        ),
        RpcDispatch::RejectedStaleSession
    );
}

#[test]
fn pre_ready_method_rejected() {
    let binding = noko_mesh::ingress::PeerBinding {
        env_id: "peer-env".into(),
        active_bot: None,
        known_epoch: 0,
    };
    assert_eq!(
        dispatch_rpc(
            1024,
            &binding,
            &ConnPhase::Unauthenticated,
            StreamClass::Control,
            1,
            WireMethod::AgentHeartbeat
        ),
        RpcDispatch::RejectedPreReady
    );
}

#[test]
fn sub_to_sub_pair_rejected() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let _guard = start_node_epoch(dir.path()).unwrap();
    let store = HandshakeStore::open(dir.path(), NodeRole::Sub, "local-env").unwrap();
    store
        .enroll_peer("peer-env", &peer(), NodeRole::Sub)
        .unwrap();
    assert!(matches!(
        store.handle_hello(&ConnPhase::Unauthenticated, &peer(), &hello(1, "bot")),
        Err(HandshakeError::RoleForbidden)
    ));
}

#[test]
fn unsupported_version_rejected() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let _guard = start_node_epoch(dir.path()).unwrap();
    let store = HandshakeStore::open(dir.path(), NodeRole::Main, "local-env").unwrap();
    store
        .enroll_peer("peer-env", &peer(), NodeRole::Sub)
        .unwrap();
    let mut params = hello(1, "bot");
    params.protocol_versions = vec![1];
    assert!(matches!(
        store.handle_hello(&ConnPhase::Unauthenticated, &peer(), &params),
        Err(HandshakeError::UnsupportedVersion)
    ));
}

#[test]
fn second_nodebot_same_env_locked() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let first = start_node_epoch(dir.path()).unwrap();
    assert!(matches!(
        start_node_epoch(dir.path()),
        Err(HandshakeError::AlreadyRunning)
    ));
    let epoch = first.epoch;
    drop(first);
    let next = start_node_epoch(dir.path()).unwrap();
    assert_eq!(next.epoch, epoch + 1);
}

#[tokio::test]
async fn spoofed_peer_rejected_before_yamux() {
    use noko_mesh::framing::MeshLimits;
    use noko_mesh::identity::{ListenPolicy, StaticPeerResolver};
    use noko_mesh::transport::MeshConnection;
    use tokio::net::{TcpListener, TcpStream};

    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let _guard = start_node_epoch(dir.path()).unwrap();
    let store = HandshakeStore::open(dir.path(), NodeRole::Sub, "local-env").unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let client = TcpStream::connect(address).await.unwrap();
    let result = MeshConnection::accept(
        &listener,
        ListenPolicy::Loopback,
        &StaticPeerResolver::default(),
        store,
        MeshLimits::default(),
    )
    .await;
    assert!(result.is_err());
    drop(client);
}

#[test]
fn main_fences_stale_hello_result() {
    use noko_mesh::rpc::HelloResult;
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let _guard = start_node_epoch(dir.path()).unwrap();
    let store = HandshakeStore::open(dir.path(), NodeRole::Main, "local-env").unwrap();
    store
        .enroll_peer("peer-env", &peer(), NodeRole::Sub)
        .unwrap();
    let mut result = HelloResult {
        version: 2,
        env_id: "peer-env".into(),
        bot_id: "bot-a".into(),
        epoch: 4,
        role: NodeRole::Sub,
    };
    store
        .validate_result(&ConnPhase::Unauthenticated, &peer(), &result)
        .unwrap();
    result.epoch = 3;
    assert!(matches!(
        store.validate_result(&ConnPhase::Unauthenticated, &peer(), &result),
        Err(HandshakeError::StaleEpoch)
    ));
}

#[test]
fn unenrolled_and_mismatched_claimed_roles_are_rejected() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let _guard = start_node_epoch(dir.path()).unwrap();
    let store = HandshakeStore::open(dir.path(), NodeRole::Main, "local-env").unwrap();
    assert!(matches!(
        store.handle_hello(&ConnPhase::Unauthenticated, &peer(), &hello(1, "bot")),
        Err(HandshakeError::AuthRequired)
    ));
    store
        .enroll_peer("peer-env", &peer(), NodeRole::Sub)
        .unwrap();
    let mut params = hello(1, "bot");
    params.role = NodeRole::Main;
    assert!(matches!(
        store.handle_hello(&ConnPhase::Unauthenticated, &peer(), &params),
        Err(HandshakeError::RoleForbidden)
    ));
    assert_eq!(store.binding("peer-env").unwrap().unwrap().known_epoch, 0);
}
