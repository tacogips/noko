//! Structured snapshot rejections.

use std::fmt;

use serde_json::{Map, Value};

/// Adapter failure class of a snapshot rejection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FailureCode {
    PolicyBlocked,
    ProviderError,
    InvalidOutput,
}

impl FailureCode {
    /// Stable wire spelling.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::PolicyBlocked => "policy_blocked",
            Self::ProviderError => "provider_error",
            Self::InvalidOutput => "invalid_output",
        }
    }
}

impl fmt::Display for FailureCode {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.as_str())
    }
}

/// Known facts about a rejection. File content is never included.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct FailureContext {
    pub branch: Option<String>,
    pub node: Option<String>,
    pub phase: Option<String>,
    pub selection: Option<String>,
    pub root: Option<String>,
    pub path: Option<String>,
    pub observed: Option<u64>,
    pub limit: Option<u64>,
    pub retryable: Option<bool>,
    /// Set for unclassified filesystem errors, whose reason is rewritten with
    /// the operation (capture or reduce) that encountered them.
    filesystem: bool,
}

/// A structured capture, reduce or selection failure.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SnapshotFailure {
    pub code: FailureCode,
    pub reason: String,
    pub context: Box<FailureContext>,
}

impl SnapshotFailure {
    pub(super) fn new(code: FailureCode, reason: impl Into<String>) -> Self {
        Self {
            code,
            reason: reason.into(),
            context: Box::default(),
        }
    }

    pub(super) fn policy(reason: impl Into<String>) -> Self {
        Self::new(FailureCode::PolicyBlocked, reason)
    }

    /// A concurrent change of an observed entry.
    pub(super) fn mutation(path: &str) -> Self {
        let mut failure = Self::new(
            FailureCode::ProviderError,
            "entry changed during fanout snapshot; retry",
        )
        .path(path);
        failure.context.retryable = Some(true);
        failure
    }

    pub(super) fn filesystem(error: impl fmt::Display, path: &str) -> Self {
        let mut failure = Self::new(FailureCode::ProviderError, error.to_string()).path(path);
        failure.context.filesystem = true;
        failure
    }

    /// Prefix the reason of an unclassified filesystem error.
    pub(super) fn describe_filesystem(mut self, prefix: &str) -> Self {
        if self.context.filesystem {
            self.context.filesystem = false;
            self.reason = format!("{prefix}: {}", self.reason);
        }
        self
    }

    pub(super) fn path(mut self, path: &str) -> Self {
        self.context.path = Some(path.to_owned());
        self
    }

    pub(super) fn selection(mut self, selection: &str) -> Self {
        self.context.selection = Some(selection.to_owned());
        self
    }

    pub(super) fn root(mut self, root: &str) -> Self {
        self.context.root = Some(root.to_owned());
        self
    }

    pub(super) fn bounds(mut self, observed: u64, limit: u64) -> Self {
        self.context.observed = Some(observed);
        self.context.limit = Some(limit);
        self
    }

    /// Fill selection and root only where not already known.
    pub(super) fn annotated(mut self, selection: &str, root: &str) -> Self {
        self.context
            .selection
            .get_or_insert_with(|| selection.to_owned());
        self.context.root.get_or_insert_with(|| root.to_owned());
        self
    }

    /// Record where the failure happened. `step_label` yields phase and node
    /// unless `phase` overrides the former.
    pub(super) fn at(
        mut self,
        branch: Option<&str>,
        step_label: &str,
        phase: Option<&str>,
    ) -> Self {
        let (derived, node) = if let Some(node) = step_label.strip_prefix("before:") {
            ("before-node", Some(node))
        } else if let Some(node) = step_label.strip_prefix("after:") {
            ("after-node", Some(node))
        } else {
            (step_label, None)
        };
        self.context.branch = branch.map(str::to_owned);
        self.context.node = node.map(str::to_owned);
        self.context.phase = Some(phase.unwrap_or(derived).to_owned());
        self
    }

    /// The durable diagnostic object. Call after [`Self::at`].
    pub(super) fn diagnostic(&self, step_label: &str) -> Value {
        let context = &self.context;
        let mut object = Map::new();
        object.insert("reason".into(), self.reason.clone().into());
        object.insert("code".into(), self.code.as_str().into());
        object.insert("stepId".into(), step_label.into());
        for (key, value) in [
            ("phase", &context.phase),
            ("branchId", &context.branch),
            ("node", &context.node),
            ("selection", &context.selection),
            ("root", &context.root),
            ("path", &context.path),
        ] {
            if let Some(value) = value {
                object.insert(key.into(), value.clone().into());
            }
        }
        if let Some(observed) = context.observed {
            object.insert("observed".into(), observed.into());
        }
        if let Some(limit) = context.limit {
            object.insert("limit".into(), limit.into());
        }
        if let Some(retryable) = context.retryable {
            object.insert("retryable".into(), retryable.into());
        }
        Value::Object(object)
    }
}

/// `key=value` fields of a diagnostic in their fixed order.
pub(super) fn diagnostic_fields(diagnostic: &Map<String, Value>) -> Vec<String> {
    [
        "branchId",
        "node",
        "phase",
        "selection",
        "root",
        "path",
        "observed",
        "limit",
    ]
    .into_iter()
    .filter_map(|key| {
        let label = if key == "branchId" { "branch" } else { key };
        match diagnostic.get(key)? {
            Value::String(value) => Some(format!("{label}={value}")),
            Value::Number(value) => Some(format!("{label}={value}")),
            _ => None,
        }
    })
    .collect()
}

impl fmt::Display for SnapshotFailure {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{}: {}", self.code, self.reason)?;
        let diagnostic = self.diagnostic("");
        let fields = diagnostic
            .as_object()
            .map(diagnostic_fields)
            .unwrap_or_default();
        if !fields.is_empty() {
            write!(formatter, " [{}]", fields.join(" "))?;
        }
        Ok(())
    }
}

impl std::error::Error for SnapshotFailure {}
