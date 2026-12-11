//! Matrix transport and durable delivery primitives.
#![allow(dead_code)]
mod config;
mod http;
mod intake;
mod matrix;
mod worker;
pub(crate) use config::*;
pub(crate) use http::*;
pub(crate) use matrix::*;
pub(crate) use worker::*;

#[cfg(test)]
mod loopback_tests;
