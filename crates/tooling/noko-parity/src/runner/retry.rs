//! Bounded whole-case retries for named-port allocation races.
use super::{ChildProductRunner, safe_component};
use crate::{CaseEvidence, ParityCase, ParityError, PinnedProduct, ProductRunner};
use std::fs;

impl ProductRunner for ChildProductRunner {
    fn run_case(
        &self,
        target: &PinnedProduct,
        case: &ParityCase,
    ) -> Result<CaseEvidence, ParityError> {
        safe_component(&target.name)?;
        safe_component(&case.id.0)?;
        let dir = self.run_dir.join(&target.name).join(&case.id.0);
        for attempt in 1..=3 {
            // Remove prior current evidence so an early setup failure cannot be
            // mistaken for evidence produced by this attempt.
            for name in ["evidence.json", "failure.json", "egress.json"] {
                let path = dir.join(name);
                if path.exists() {
                    fs::remove_file(path)?;
                }
            }
            let result = self.run_once(target, case);
            let attempt_dir = dir.join("attempts").join(attempt.to_string());
            fs::create_dir_all(&attempt_dir)?;
            for name in ["evidence.json", "failure.json", "egress.json"] {
                let path = dir.join(name);
                if path.exists() {
                    fs::copy(path, attempt_dir.join(name))?;
                }
            }
            if !matches!(result, Err(ParityError::DaemonStartRetry(_))) || attempt == 3 {
                return result;
            }
        }
        unreachable!("the final attempt always returns")
    }
}
