//! Stable command handler contract.
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;
mod call_step;
mod catalog;
mod exec;
mod hook;
mod maintenance;
mod node;
pub(crate) mod plugin;
mod rrun;
mod run;
mod sandbox;
mod security;
mod services;
mod session;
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
    }
}
pub(crate) fn help(top: TopLevel) -> &'static str {
    match top {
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
