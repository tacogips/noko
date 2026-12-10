//! Fail-closed checks for authenticated mesh ingress and connection dispatch.

use crate::framing::StreamClass;
use crate::rpc::{ErrorCode, NodeRole, WireMethod, method_stream_class, role_allowed_v2};

/// The authenticated metadata considered by the mesh/v2 ingress gate.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MeshIngress {
    pub peer_authenticated: bool,
    pub session_ready: bool,
    pub negotiated_v2: bool,
    pub sender_role: NodeRole,
    pub receiver_role: NodeRole,
    pub method: WireMethod,
    pub stream_class: StreamClass,
    pub hop_count: u64,
    pub msg_epoch: u64,
    pub known_epoch: u64,
}

/// First failing condition in the formal ingress predicate.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IngressRejection {
    AuthRequired,
    PreReady,
    UnsupportedVersion,
    WrongStreamClass,
    RoleForbidden,
    StaleEpoch,
    HopLimitExceeded,
}

impl IngressRejection {
    /// Wire error corresponding to the failed condition.
    #[must_use]
    pub const fn error_code(self) -> ErrorCode {
        match self {
            Self::AuthRequired => ErrorCode::AuthRequired,
            Self::PreReady => ErrorCode::PreReady,
            Self::UnsupportedVersion => ErrorCode::UnsupportedVersion,
            Self::WrongStreamClass => ErrorCode::WrongStreamClass,
            Self::RoleForbidden => ErrorCode::RoleForbidden,
            Self::StaleEpoch => ErrorCode::StaleEpoch,
            Self::HopLimitExceeded => ErrorCode::HopLimitExceeded,
        }
    }
}

/// Mirror of `MeshDelegation.checkMeshV2Ingress`, in predicate order.
pub fn check_mesh_v2_ingress(req: &MeshIngress) -> Result<(), IngressRejection> {
    if !req.peer_authenticated {
        return Err(IngressRejection::AuthRequired);
    }
    if !req.session_ready {
        return Err(IngressRejection::PreReady);
    }
    if !req.negotiated_v2 {
        return Err(IngressRejection::UnsupportedVersion);
    }
    if req.stream_class != method_stream_class(req.method) {
        return Err(IngressRejection::WrongStreamClass);
    }
    if !role_allowed_v2(req.sender_role, req.receiver_role, req.method) {
        return Err(IngressRejection::RoleForbidden);
    }
    if req.msg_epoch != req.known_epoch {
        return Err(IngressRejection::StaleEpoch);
    }
    if req.method == WireMethod::DroneDelegate && req.hop_count >= 1 {
        return Err(IngressRejection::HopLimitExceeded);
    }
    Ok(())
}

/// Negotiated connection state, fenced against the live binding at dispatch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ConnPhase {
    Unauthenticated,
    Ready {
        version: u64,
        peer_env: String,
        peer_bot: String,
        peer_epoch: u64,
    },
    Closed,
}

/// The current peer binding used to invalidate old ready sessions.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PeerBinding {
    pub env_id: String,
    pub active_bot: Option<String>,
    pub known_epoch: u64,
}

/// Dispatch outcome matching `TailcatBotMesh.RpcDispatch`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RpcDispatch {
    Allowed,
    RejectedClosed,
    RejectedPreReady,
    RejectedStaleSession,
    RejectedWrongStreamClass,
    RejectedOversizedFrame,
}

impl RpcDispatch {
    /// Corresponding RPC error when dispatch is rejected.
    #[must_use]
    pub const fn error_code(self) -> Option<ErrorCode> {
        match self {
            Self::Allowed => None,
            Self::RejectedClosed | Self::RejectedPreReady => Some(ErrorCode::PreReady),
            Self::RejectedStaleSession => Some(ErrorCode::StaleSession),
            Self::RejectedWrongStreamClass => Some(ErrorCode::WrongStreamClass),
            Self::RejectedOversizedFrame => Some(ErrorCode::FrameTooLarge),
        }
    }
}

/// Mirror of `TailcatBotMesh.dispatchRpc` with mesh/v2 method classes.
#[must_use]
pub fn dispatch_rpc(
    max_frame_bytes: u64,
    binding: &PeerBinding,
    phase: &ConnPhase,
    class: StreamClass,
    frame_len: u64,
    method: WireMethod,
) -> RpcDispatch {
    if frame_len > max_frame_bytes {
        return RpcDispatch::RejectedOversizedFrame;
    }
    if class != method_stream_class(method) {
        return RpcDispatch::RejectedWrongStreamClass;
    }
    match phase {
        ConnPhase::Closed => RpcDispatch::RejectedClosed,
        ConnPhase::Unauthenticated if method == WireMethod::AgentHello => RpcDispatch::Allowed,
        ConnPhase::Unauthenticated => RpcDispatch::RejectedPreReady,
        ConnPhase::Ready {
            peer_env,
            peer_bot,
            peer_epoch,
            ..
        } if peer_env == &binding.env_id
            && binding.active_bot.as_ref() == Some(peer_bot)
            && *peer_epoch == binding.known_epoch =>
        {
            RpcDispatch::Allowed
        }
        ConnPhase::Ready { .. } => RpcDispatch::RejectedStaleSession,
    }
}
