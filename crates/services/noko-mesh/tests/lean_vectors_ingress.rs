use noko_mesh::framing::StreamClass;
use noko_mesh::ingress::{
    ConnPhase, IngressRejection, MeshIngress, PeerBinding, RpcDispatch, check_mesh_v2_ingress,
    dispatch_rpc,
};
use noko_mesh::rpc::{NodeRole, WireMethod};

fn vector_ingress() -> MeshIngress {
    MeshIngress {
        peer_authenticated: true,
        session_ready: true,
        negotiated_v2: true,
        sender_role: NodeRole::Main,
        receiver_role: NodeRole::Sub,
        method: WireMethod::DroneDelegate,
        stream_class: StreamClass::Task,
        hop_count: 0,
        msg_epoch: 3,
        known_epoch: 3,
    }
}

#[test]
fn lean_md_vectors_ingress() {
    let valid = vector_ingress();
    // vector_md_01: legacy method is rejected at method parsing.
    assert!("task/submit".parse::<WireMethod>().is_err());
    // vector_md_02..07
    let wrong_roles = MeshIngress {
        sender_role: NodeRole::Sub,
        receiver_role: NodeRole::Main,
        ..valid
    };
    assert_eq!(
        check_mesh_v2_ingress(&wrong_roles),
        Err(IngressRejection::RoleForbidden)
    );
    assert_eq!(check_mesh_v2_ingress(&valid), Ok(()));
    assert_eq!(
        check_mesh_v2_ingress(&MeshIngress {
            hop_count: 1,
            ..valid
        }),
        Err(IngressRejection::HopLimitExceeded)
    );
    assert_eq!(
        check_mesh_v2_ingress(&MeshIngress {
            stream_class: StreamClass::Control,
            ..valid
        }),
        Err(IngressRejection::WrongStreamClass)
    );
    assert_eq!(
        check_mesh_v2_ingress(&MeshIngress {
            msg_epoch: 2,
            ..valid
        }),
        Err(IngressRejection::StaleEpoch)
    );
    assert_eq!(
        check_mesh_v2_ingress(&MeshIngress {
            method: WireMethod::DroneProgress,
            ..valid
        }),
        Err(IngressRejection::RoleForbidden)
    );
    let all_bad = MeshIngress {
        peer_authenticated: false,
        session_ready: false,
        negotiated_v2: false,
        ..wrong_roles
    };
    assert_eq!(
        check_mesh_v2_ingress(&all_bad),
        Err(IngressRejection::AuthRequired)
    );
}

#[test]
fn lean_tm_vectors_dispatch() {
    let binding = PeerBinding {
        env_id: "env".into(),
        active_bot: Some("bot".into()),
        known_epoch: 4,
    };
    // vector_tm_08 checks size even before authentication or stream class.
    assert_eq!(
        dispatch_rpc(
            10,
            &binding,
            &ConnPhase::Unauthenticated,
            StreamClass::Control,
            11,
            WireMethod::AgentHello
        ),
        RpcDispatch::RejectedOversizedFrame
    );
    assert_eq!(
        dispatch_rpc(
            10,
            &binding,
            &ConnPhase::Unauthenticated,
            StreamClass::Task,
            11,
            WireMethod::AgentHello
        ),
        RpcDispatch::RejectedOversizedFrame
    );
    // vector_tm_09 uses the v2 delegate as the corresponding task RPC.
    assert_eq!(
        dispatch_rpc(
            10,
            &binding,
            &ConnPhase::Unauthenticated,
            StreamClass::Task,
            1,
            WireMethod::DroneDelegate
        ),
        RpcDispatch::RejectedPreReady
    );
    assert_eq!(
        dispatch_rpc(
            10,
            &binding,
            &ConnPhase::Closed,
            StreamClass::Control,
            1,
            WireMethod::DroneDelegate
        ),
        RpcDispatch::RejectedWrongStreamClass
    );
    let phase = ConnPhase::Ready {
        version: 2,
        peer_env: "env".into(),
        peer_bot: "bot".into(),
        peer_epoch: 4,
    };
    assert_eq!(
        dispatch_rpc(
            10,
            &binding,
            &phase,
            StreamClass::Task,
            1,
            WireMethod::DroneDelegate
        ),
        RpcDispatch::Allowed
    );
    let stale = PeerBinding {
        known_epoch: 5,
        ..binding
    };
    assert_eq!(
        dispatch_rpc(
            10,
            &stale,
            &phase,
            StreamClass::Task,
            1,
            WireMethod::DroneDelegate
        ),
        RpcDispatch::RejectedStaleSession
    );
}

#[test]
fn lean_vector_names_exist_mesh_ingress() {
    let source = include_str!("../../../../formal/NokoSpec/Protocol/MeshDelegation.lean");
    for name in [
        "vector_md_01",
        "vector_md_02",
        "vector_md_03",
        "vector_md_04",
        "vector_md_05",
        "vector_md_06",
        "vector_md_07",
        "vector_tm_08",
        "vector_tm_09",
    ] {
        assert!(
            source.contains(&format!("theorem {name} ")),
            "missing Lean vector {name}"
        );
    }
}
