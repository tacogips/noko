//! Mesh extension service.
#![forbid(unsafe_code)]

pub mod bundle;
pub mod db;
pub mod delegate_main;
pub mod delegate_sub;
pub mod framing;
pub mod handshake;
pub mod heartbeat;
pub mod identity;
pub mod ids;
pub mod ingress;
pub mod node;
pub mod outbox;
pub mod rpc;
pub mod scheduler;
pub mod sync;
pub mod telemetry;
pub mod transport;

mod util;
mod workspace_transport;
