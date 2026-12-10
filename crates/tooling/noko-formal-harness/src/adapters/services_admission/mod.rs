pub mod api_key_admission;
pub mod execution_admission;
pub mod http_admission;
pub mod retained_scope_policy;
mod sandbox_overlap;
pub mod server_auth_sandbox;
pub mod serving_admission;

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    let mut entries = Vec::new();
    entries.extend_from_slice(api_key_admission::ENTRIES);
    entries.extend_from_slice(execution_admission::ENTRIES);
    entries.extend_from_slice(http_admission::ENTRIES);
    entries.extend_from_slice(retained_scope_policy::ENTRIES);
    entries.extend_from_slice(server_auth_sandbox::ENTRIES);
    entries.extend_from_slice(serving_admission::ENTRIES);
    entries
}
