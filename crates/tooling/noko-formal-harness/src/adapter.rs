//! Typed mapping from oracle entries to Rust implementations.
use serde_json::Value;

pub type AdapterCall = fn(&Value) -> Result<Value, AdapterError>;
pub type Relation = fn(&Value, &Value, &Value) -> bool;

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum AdapterError {
    #[error("decode error: {0}")]
    Decode(String),
    #[error("domain error: {0}")]
    Domain(String),
    #[error("Rust error: {0}")]
    Rust(String),
}

#[derive(Clone, Copy, Debug)]
pub struct AdapterEntry {
    pub module: &'static str,
    pub function: &'static str,
    pub kind: AdapterKind,
}

#[derive(Clone, Copy, Debug)]
pub enum AdapterKind {
    Direct {
        call: AdapterCall,
    },
    Relational {
        call: AdapterCall,
        relation: Relation,
        why: &'static str,
    },
    KnownDivergence {
        call: AdapterCall,
        relation: Relation,
        finding: &'static str,
        applies: fn(&Value) -> bool,
    },
    Exempt(Exemption),
    Pending,
}

#[derive(Clone, Copy, Debug)]
pub enum Exemption {
    ModelHelper {
        covered_by: &'static str,
    },
    ModelFixture,
    CoveredByStorediff {
        op: &'static str,
    },
    NeedsHook {
        crate_name: &'static str,
        item: &'static str,
        why: &'static str,
    },
    NonRuntimePolicy {
        reference: &'static str,
    },
    Unshipped {
        decision: &'static str,
        ship_marker_crate: &'static str,
    },
}

impl AdapterKind {
    pub fn call(self) -> Option<AdapterCall> {
        match self {
            Self::Direct { call }
            | Self::Relational { call, .. }
            | Self::KnownDivergence { call, .. } => Some(call),
            Self::Exempt(_) | Self::Pending => None,
        }
    }
}
