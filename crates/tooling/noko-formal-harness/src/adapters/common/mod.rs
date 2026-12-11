pub mod external_api_test_policy;
pub mod google_token_source;
pub mod toml_subset;
pub mod write_retry;

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    let mut entries = Vec::new();
    entries.extend_from_slice(external_api_test_policy::ENTRIES);
    entries.extend_from_slice(google_token_source::ENTRIES);
    entries.extend_from_slice(toml_subset::ENTRIES);
    entries.extend_from_slice(write_retry::ENTRIES);
    entries
}
