//! Owner-private instance storage and control-plane operations.
pub(crate) mod client;
mod control;
pub(crate) mod store;
pub(crate) use control::handle_control;
