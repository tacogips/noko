pub mod dir_txn_atomicity;
pub mod pkg_registry_resolve;
pub mod remote_report;
pub mod rerun_review;
pub mod retention_policy;
pub mod work_runtime;

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    let mut entries = Vec::new();
    entries.extend_from_slice(dir_txn_atomicity::ENTRIES);
    entries.extend_from_slice(pkg_registry_resolve::ENTRIES);
    entries.extend_from_slice(remote_report::ENTRIES);
    entries.extend_from_slice(rerun_review::ENTRIES);
    entries.extend_from_slice(retention_policy::ENTRIES);
    entries.extend_from_slice(work_runtime::ENTRIES);
    entries
}
