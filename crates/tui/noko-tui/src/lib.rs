//! Terminal front end and nonblocking host bridge for the serve control plane.
#![forbid(unsafe_code)]

pub mod app;
pub mod bridge;
pub mod delegator;
mod render;
pub mod shell;

pub mod views;
