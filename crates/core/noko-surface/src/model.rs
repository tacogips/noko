//! Public control surface model.

/// A user-facing control surface.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum SurfaceKind {
    Cli,
    GraphQl,
    WebApi,
    Library,
}

/// Availability of an operation on a surface.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Availability {
    Implemented,
    Blocked { evidence: &'static str },
    Excluded { reason: &'static str },
}

/// A concrete representation of an operation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Binding {
    Cli {
        path: &'static str,
        options: &'static [&'static str],
    },
    GraphQl {
        root: &'static str,
        field: &'static str,
    },
    WebApi {
        method: &'static str,
        path: &'static str,
    },
    Library {
        entry_point: &'static str,
    },
    Skill {
        name: &'static str,
    },
}

/// A capability and its surface representations.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Operation {
    pub id: &'static str,
    pub family: &'static str,
    pub summary: &'static str,
    pub bindings: &'static [Binding],
    pub availability: &'static [(SurfaceKind, Availability)],
}

/// An invariant or parity failure.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParityViolation {
    pub surface: Option<SurfaceKind>,
    pub subject: String,
    pub reason: String,
}
