pub mod api_key_admission;
pub mod execution_admission;
pub mod http_admission;
pub mod retained_scope_policy;
pub mod server_auth_sandbox;
pub mod serving_admission;

pub(crate) const GENERATORS: &[super::Generator] = &[
    api_key_admission::GENERATOR,
    execution_admission::GENERATOR,
    http_admission::GENERATOR,
    retained_scope_policy::GENERATOR,
    server_auth_sandbox::GENERATOR,
    serving_admission::GENERATOR,
];
