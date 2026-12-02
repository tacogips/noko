//! Workflow command dispatch.
use super::{Parsed, UsageError};
use crate::cli::toplevel::TopLevel;

mod consolidate;
mod copy;
mod definition;
mod inspect;
mod lifecycle;
mod list;
mod manifest;
mod register;
mod self_improve;
mod validate;
mod versions;

pub(crate) fn parse(top: TopLevel, argv: &[String]) -> Parsed {
    match (top, argv.first().map(String::as_str)) {
        (TopLevel::Workflow, Some("run")) => super::run::parse(TopLevel::Run, &argv[1..]),
        (TopLevel::Workflow, Some("package")) => super::work::parse(TopLevel::Package, &argv[1..]),
        (TopLevel::Workflow, Some(action @ ("update" | "delete" | "activate" | "deactivate"))) => {
            lifecycle::parse(action, &argv[1..])
        }
        (TopLevel::Workflow, Some("self-improve")) => self_improve::parse(&argv[1..]),
        (TopLevel::Workflow, Some("consolidate")) => consolidate::parse(&argv[1..]),
        (TopLevel::Workflow, Some("definition")) if argv.len() > 1 => {
            definition::parse(&argv[1], &argv[2..])
        }
        (TopLevel::Workflow, Some("manifest")) if argv.get(1).is_some_and(|v| v == "validate") => {
            manifest::parse(&argv[2..])
        }
        (TopLevel::Workflow, Some("restore")) => versions::parse("restore", &argv[1..]),
        (TopLevel::Workflow, Some("versions")) => versions::parse("versions", &argv[1..]),
        (TopLevel::Workflow, Some("version")) if argv.len() > 1 => {
            versions::parse(&argv[1], &argv[2..])
        }
        (TopLevel::Workflow, Some(action @ ("checkout" | "create"))) => {
            copy::parse(action, &argv[1..])
        }
        (TopLevel::Workflow, Some("validate")) => validate::parse(&argv[1..]),
        (TopLevel::Workflow, Some("list")) => list::parse(&argv[1..]),
        (TopLevel::Workflow, Some("register")) => register::parse(&argv[1..]),
        (TopLevel::Workflow, Some("inspect" | "usage")) => inspect::parse(&argv[1..], false),
        (TopLevel::Workflow, Some("status")) => inspect::parse(&argv[1..], true),
        _ => Err(UsageError(format!("unsupported {} command", top.name()))),
    }
}
pub(crate) fn help(top: TopLevel) -> &'static str {
    match top {
        TopLevel::Workflow => {
            "Usage: noko workflow <validate|inspect|usage|list|status|register|update|delete|activate|deactivate|consolidate|manifest|checkout|create|self-improve|versions|version|restore|definition|run|package> [arguments]"
        }
        TopLevel::Node => "Usage: noko node [arguments]",
        TopLevel::Rrun => "Usage: noko rrun [arguments]",
        TopLevel::CallStep => "Usage: noko call-step [arguments]",
        TopLevel::WorkflowCall => "Usage: noko workflow-call [arguments]",
        _ => unreachable!("incorrect command module"),
    }
}
