pub mod dir_txn_atomicity;
pub mod pkg_registry_resolve;
pub mod remote_report;
pub mod rerun_review;
pub mod retention_policy;
pub mod work_runtime;

pub(crate) const GENERATORS: &[super::Generator] = &[
    dir_txn_atomicity::GENERATOR,
    pkg_registry_resolve::GENERATOR,
    remote_report::GENERATOR,
    rerun_review::GENERATOR,
    retention_policy::GENERATOR,
    work_runtime::GENERATOR,
];
