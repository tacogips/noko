//! Differential execution of transaction sequences.
//!
//! Adapter snapshots are fallible: SQL reads can fail independently of the
//! modeled transaction. Such failures are reported as store infrastructure
//! errors, rather than as model differences. Other store adapters should use
//! the same signature.
use super::snapshot::LogicalSnapshot;
use serde_json::Value;

pub type ErrorClass = String;

pub trait StoreAdapter {
    type Op;
    fn apply(&mut self, op: &Self::Op) -> Result<Value, ErrorClass>;
    fn snapshot(&self) -> Result<LogicalSnapshot, String>;
}

pub trait RelOracle {
    type Op;
    fn apply(&mut self, op: &Self::Op) -> Result<Value, ErrorClass>;
    fn snapshot(&self) -> LogicalSnapshot;
}

#[derive(Debug, thiserror::Error)]
#[error("storediff step {step}: {detail}")]
pub struct CompareError {
    pub step: usize,
    pub kind: CompareFailureKind,
    pub detail: String,
}

/// Distinguishes a model disagreement from a failed oracle invocation.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum CompareFailureKind {
    ModelDifference,
    OracleInfrastructure,
    StoreInfrastructure,
}

/// Compare error classes and relational state after each step, including failures.
pub fn compare_ops<O, S, R>(ops: &[O], store: &mut S, oracle: &mut R) -> Result<(), CompareError>
where
    S: StoreAdapter<Op = O>,
    R: RelOracle<Op = O>,
{
    for (step, op) in ops.iter().enumerate() {
        let snapshot_failure = |error: String| CompareError {
            step,
            kind: CompareFailureKind::StoreInfrastructure,
            detail: format!("store snapshot: {error}"),
        };
        let mut before_store = store.snapshot().map_err(snapshot_failure)?;
        let mut before_oracle = oracle.snapshot();
        before_store.normalize();
        before_oracle.normalize();
        let actual = store.apply(op);
        if let Err(error) = &actual
            && error.starts_with("store: ")
        {
            return Err(CompareError {
                step,
                kind: CompareFailureKind::StoreInfrastructure,
                detail: error.clone(),
            });
        }
        let expected = oracle.apply(op);
        // WorkOracle reserves this prefix for transport and protocol failures;
        // these are harness failures, not values of Lean's WorkError enum.
        if let Err(error) = &expected
            && error.starts_with("oracle:")
        {
            return Err(CompareError {
                step,
                kind: CompareFailureKind::OracleInfrastructure,
                detail: error.clone(),
            });
        }
        let mut after_store = store.snapshot().map_err(snapshot_failure)?;
        let mut after_oracle = oracle.snapshot();
        after_store.normalize();
        after_oracle.normalize();
        let fail = |detail: String| CompareError {
            step,
            kind: CompareFailureKind::ModelDifference,
            detail,
        };
        if actual.as_ref().err() != expected.as_ref().err() {
            return Err(fail(format!(
                "error class differs: store={:?}, oracle={:?}",
                actual.as_ref().err(),
                expected.as_ref().err()
            )));
        }
        if actual.is_err() && before_store != after_store {
            return Err(fail("failed store operation changed state".into()));
        }
        if expected.is_err() && before_oracle != after_oracle {
            return Err(fail("failed oracle operation changed state".into()));
        }
        if after_store != after_oracle {
            return Err(fail(format!(
                "snapshot differs: store={after_store:?}, oracle={after_oracle:?}"
            )));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::storediff::{CanonValue, LogicalRow};
    struct Fake {
        state: LogicalSnapshot,
        mutate: bool,
    }
    impl Fake {
        fn run(&mut self) -> Result<Value, ErrorClass> {
            if self.mutate {
                let mut row = LogicalRow::new();
                row.insert("id".into(), CanonValue::Int("1".into()));
                self.state
                    .tables
                    .entry("rows".into())
                    .or_default()
                    .push(row);
            }
            Err("rejected".into())
        }
    }
    impl StoreAdapter for Fake {
        type Op = ();
        fn apply(&mut self, _: &()) -> Result<Value, ErrorClass> {
            self.run()
        }
        fn snapshot(&self) -> Result<LogicalSnapshot, String> {
            Ok(self.state.clone())
        }
    }
    impl RelOracle for Fake {
        type Op = ();
        fn apply(&mut self, _: &()) -> Result<Value, ErrorClass> {
            self.run()
        }
        fn snapshot(&self) -> LogicalSnapshot {
            self.state.clone()
        }
    }
    #[test]
    fn rejects_mutation_on_failure_even_if_both_sides_mutate() {
        let mut a = Fake {
            state: LogicalSnapshot::default(),
            mutate: true,
        };
        let mut b = Fake {
            state: LogicalSnapshot::default(),
            mutate: true,
        };
        assert!(compare_ops(&[()], &mut a, &mut b).is_err());
    }

    #[test]
    fn snapshot_failure_is_not_a_model_difference() {
        struct BrokenStore;
        impl StoreAdapter for BrokenStore {
            type Op = ();
            fn apply(&mut self, _: &()) -> Result<Value, ErrorClass> {
                unreachable!()
            }
            fn snapshot(&self) -> Result<LogicalSnapshot, String> {
                Err("query failed".into())
            }
        }
        let mut oracle = Fake {
            state: LogicalSnapshot::default(),
            mutate: false,
        };
        let error = compare_ops(&[()], &mut BrokenStore, &mut oracle).unwrap_err();
        assert_eq!(error.kind, CompareFailureKind::StoreInfrastructure);
        assert_eq!(error.detail, "store snapshot: query failed");
    }

    #[test]
    fn oracle_transport_failure_is_not_a_model_difference() {
        struct BrokenOracle;
        impl RelOracle for BrokenOracle {
            type Op = ();
            fn apply(&mut self, _: &()) -> Result<Value, ErrorClass> {
                Err("oracle: process exited".into())
            }
            fn snapshot(&self) -> LogicalSnapshot {
                LogicalSnapshot::default()
            }
        }
        let mut store = Fake {
            state: LogicalSnapshot::default(),
            mutate: false,
        };
        let error = compare_ops(&[()], &mut store, &mut BrokenOracle).unwrap_err();
        assert_eq!(error.kind, CompareFailureKind::OracleInfrastructure);
        assert_eq!(error.detail, "oracle: process exited");
    }
}
