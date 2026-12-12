//! Stable command handler contract.
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;
mod board;
mod call_step;
mod catalog;
#[cfg(test)]
mod conditional_operand_tests;
mod config;
mod drone;
mod exec;
mod hook;
mod knowledge;
mod maintenance;
mod mesh;
mod node;
pub(crate) mod plugin;
mod research;
mod rrun;
pub(crate) mod run;
mod sandbox;
mod search;
mod security;
mod send;
mod services;
mod session;
mod topic;
mod tui;
mod voice;
mod work;
mod workflow;
mod workflow_call;
#[derive(Debug, thiserror::Error)]
#[error("{0}")]
pub(crate) struct UsageError(pub(crate) String);
pub(crate) trait Invocation: Send {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>>;
}
pub(crate) type Parsed = Result<Box<dyn Invocation>, UsageError>;
pub(crate) fn parse(top: TopLevel, argv: &[String]) -> Parsed {
    match top {
        TopLevel::Tui => tui::parse(top, argv),
        TopLevel::Send => send::parse(top, argv),
        TopLevel::Research => research::parse(top, argv),
        TopLevel::Topic => topic::parse(top, argv),
        TopLevel::Drone => drone::parse(top, argv),
        TopLevel::Mesh => mesh::parse(top, argv),
        TopLevel::Board => board::parse(top, argv),
        TopLevel::Knowledge => knowledge::parse(top, argv),
        TopLevel::Search => search::parse(top, argv),
        TopLevel::Run => run::parse(top, argv),
        TopLevel::Node => node::parse(top, argv),
        TopLevel::Workflow => workflow::parse(top, argv),
        TopLevel::Rrun => rrun::parse(top, argv),
        TopLevel::CallStep => call_step::parse(top, argv),
        TopLevel::WorkflowCall => workflow_call::parse(top, argv),
        TopLevel::Session | TopLevel::Loop => session::parse(top, argv),
        TopLevel::Task | TopLevel::Specialist | TopLevel::Package => work::parse(top, argv),
        TopLevel::Plugin => plugin::parse(top, argv),
        TopLevel::Hook => hook::parse(top, argv),
        TopLevel::Serve
        | TopLevel::Graphql
        | TopLevel::Gql
        | TopLevel::Events
        | TopLevel::Routine
        | TopLevel::Instance
        | TopLevel::Environment => services::parse(top, argv),
        TopLevel::Auth | TopLevel::Version => security::parse(top, argv),
        TopLevel::Model | TopLevel::Provider => catalog::parse(top, argv),
        TopLevel::Memory
        | TopLevel::Cache
        | TopLevel::Doctor
        | TopLevel::Storage
        | TopLevel::Gc => maintenance::parse(top, argv),
        TopLevel::Sandbox | TopLevel::Setup => sandbox::parse(top, argv),
        TopLevel::Voice => voice::parse(top, argv),
        TopLevel::Config => config::parse(top, argv),
    }
}
pub(crate) fn help(top: TopLevel) -> &'static str {
    match top {
        TopLevel::Tui => tui::help(top),
        TopLevel::Send => send::help(top),
        TopLevel::Research => research::help(top),
        TopLevel::Topic => topic::help(top),
        TopLevel::Drone => drone::help(top),
        TopLevel::Mesh => mesh::help(top),
        TopLevel::Board => board::help(top),
        TopLevel::Knowledge => knowledge::help(top),
        TopLevel::Search => search::help(top),
        TopLevel::Run => run::help(top),
        TopLevel::Node => node::help(top),
        TopLevel::Workflow => workflow::help(top),
        TopLevel::Rrun => rrun::help(top),
        TopLevel::CallStep => call_step::help(top),
        TopLevel::WorkflowCall => workflow_call::help(top),
        TopLevel::Session | TopLevel::Loop => session::help(top),
        TopLevel::Task | TopLevel::Specialist | TopLevel::Package => work::help(top),
        TopLevel::Plugin => plugin::help(top),
        TopLevel::Hook => hook::help(top),
        TopLevel::Serve
        | TopLevel::Graphql
        | TopLevel::Gql
        | TopLevel::Events
        | TopLevel::Routine
        | TopLevel::Instance
        | TopLevel::Environment => services::help(top),
        TopLevel::Auth | TopLevel::Version => security::help(top),
        TopLevel::Model | TopLevel::Provider => catalog::help(top),
        TopLevel::Memory
        | TopLevel::Cache
        | TopLevel::Doctor
        | TopLevel::Storage
        | TopLevel::Gc => maintenance::help(top),
        TopLevel::Sandbox | TopLevel::Setup => sandbox::help(top),
        TopLevel::Voice => voice::help(top),
        TopLevel::Config => config::help(top),
    }
}
struct Stub(TopLevel);
impl Invocation for Stub {
    fn execute<'a>(
        self: Box<Self>,
        _ctx: &'a Composition,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            if self.0 == TopLevel::Version {
                println!("{}", noko_buildinfo::format_version("noko"));
                ExitStatus::Success
            } else {
                eprintln!("{} is not available in this build", self.0.name());
                ExitStatus::Failure
            }
        })
    }
}
