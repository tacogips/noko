//! Service command dispatch.
use super::Parsed;
use crate::cli::toplevel::TopLevel;
mod events;
mod graphql;
mod instance;
mod routine;
mod serve;

pub(crate) fn parse(top: TopLevel, argv: &[String]) -> Parsed {
    match top {
        TopLevel::Serve => serve::parse(top, argv),
        TopLevel::Graphql | TopLevel::Gql => graphql::parse(top, argv),
        TopLevel::Events => events::parse(top, argv),
        TopLevel::Routine => routine::parse(top, argv),
        TopLevel::Instance | TopLevel::Environment => instance::parse(top, argv),
        _ => unreachable!("incorrect command module"),
    }
}
pub(crate) fn help(top: TopLevel) -> &'static str {
    match top {
        TopLevel::Serve => serve::help(top),
        TopLevel::Graphql | TopLevel::Gql => graphql::help(top),
        TopLevel::Events => events::help(top),
        TopLevel::Routine => routine::help(top),
        TopLevel::Instance | TopLevel::Environment => instance::help(top),
        _ => unreachable!("incorrect command module"),
    }
}
