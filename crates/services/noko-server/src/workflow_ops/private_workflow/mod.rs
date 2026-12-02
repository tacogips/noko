//! Admission-backed host boundary; production resources require guest readiness.
mod binding;
mod host;
mod launcher;
mod plan;
mod protocol;
mod provision;
pub mod worker;
#[cfg(test)]
mod worker_tests;
pub use provision::PrivateHostResources;
pub(super) use provision::dispatch;
#[cfg(test)]
mod tests;
