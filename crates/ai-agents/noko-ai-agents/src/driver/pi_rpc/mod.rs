//! First-party pi RPC execution through a host-provisioned confined launcher.
pub mod policy;
mod session;
pub mod wire;
pub use session::ConfinedPiExecutor;
