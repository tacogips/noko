//! Riela step-loop and failurePolicy semantics against the real runner, local
//! publisher and SQLite store. Expected step sequences come from Riela's
//! `DefaultLoopGuardTests.swift`, `DeterministicWorkflowRunnerLoopPolicyTests.swift`
//! and `WorkflowStepFailurePolicyTests.swift` at 1ef4e014.
#![cfg(unix)]

mod budget;
mod convergence;
mod failure_policy;
mod harness;
