//! Work Runtime, specialist and workflow package commands.
use super::Parsed;
use crate::cli::toplevel::TopLevel;
mod package;
mod specialist;
mod task;

pub(crate) fn parse(top: TopLevel, argv: &[String]) -> Parsed {
    match top {
        TopLevel::Task => task::parse(argv),
        TopLevel::Specialist => specialist::parse(argv),
        TopLevel::Package => package::parse(argv),
        _ => unreachable!("incorrect command module"),
    }
}
pub(crate) fn help(top: TopLevel) -> &'static str {
    match top {
        TopLevel::Task => task::help(),
        TopLevel::Specialist => specialist::help(),
        TopLevel::Package => package::help(),
        _ => unreachable!("incorrect command module"),
    }
}
