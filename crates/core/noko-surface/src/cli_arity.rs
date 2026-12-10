//! Argument arity metadata for maintenance commands.

use crate::{Binding, catalog};

/// Whether a CLI option takes a value.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CliOptionArity {
    /// A switch that must not have an attached value.
    Boolean,
    /// An option that requires a value.
    Value,
}

/// Looks up the arity of a maintenance option by its catalog path and spelling.
///
/// Returns `None` for unknown options and for commands outside the maintenance
/// families, whose arities are not yet represented here.
#[must_use]
pub fn cli_option_arity(path: &str, option: &str) -> Option<CliOptionArity> {
    let operation = catalog().iter().find(|operation| {
        matches!(operation.family, "memory" | "cache" | "doctor" | "storage" | "gc" | "session" | "loop" | "observe" | "retention")
            && operation.bindings.iter().any(|binding| {
                matches!(binding, Binding::Cli { path: candidate, options } if *candidate == path && options.contains(&option))
            })
    })?;
    let boolean = match operation.id {
        "memory.save" | "memory.load" | "memory.search" | "memory.metadata" | "memory.tags"
        | "memory.related-ids" => option == "--all-workflows",
        "session.reconcile" => option == "--apply",
        "session.monitor" => option == "--require-app",
        "session.progress" => matches!(option, "--follow" | "--include-children"),
        "session.logs" | "session.continue" => option == "--follow",
        "session.prune" => option == "--dry-run",
        "session.resume" => matches!(option, "--retry-failed-step" | "--cancel-interrupted"),
        "session.rerun" => option == "--preserve-history",
        "loop.gates" => option == "--check",
        "loop.baseline.set" | "loop.baseline.show" | "loop.baseline.clear" => option == "--force",
        "memory.update" => matches!(option, "--all-workflows" | "--clear-files"),
        "memory.retire-history" | "gc.sweep" => option == "--dry-run",
        "storage.compact" => matches!(option, "--apply" | "--allow-live-vacuum"),
        "storage.container" => option == "--reclaim",
        _ => false,
    };
    Some(if boolean {
        CliOptionArity::Boolean
    } else {
        CliOptionArity::Value
    })
}

#[cfg(test)]
mod tests {
    use super::{CliOptionArity, cli_option_arity};

    #[test]
    fn maintenance_arity_is_scoped_to_catalog_options() {
        assert_eq!(
            cli_option_arity("noko storage compact", "--apply"),
            Some(CliOptionArity::Boolean)
        );
        assert_eq!(
            cli_option_arity("noko storage compact", "--output"),
            Some(CliOptionArity::Value)
        );
        assert_eq!(cli_option_arity("noko storage container", "--apply"), None);
        assert_eq!(cli_option_arity("noko plugin update", "--output"), None);
    }
}
