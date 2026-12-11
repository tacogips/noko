pub mod external_api_test_policy;
pub mod google_token_source;
pub mod toml_subset;
pub mod write_retry;

pub(crate) const GENERATORS: &[super::Generator] = &[
    external_api_test_policy::GENERATOR,
    google_token_source::GENERATOR,
    toml_subset::GENERATOR,
    write_retry::GENERATOR,
];
