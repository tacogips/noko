//! Owner-private instance storage and control-plane operations.
pub(crate) mod client;
mod control;
pub(crate) mod effective;
pub(crate) mod execution;
pub(crate) mod profile;
pub(crate) mod remote;
pub(crate) mod store;
pub(crate) mod tui_control;
pub(crate) mod tui_snapshot;
pub(crate) use control::handle_control;
