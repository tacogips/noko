mod automation;
mod gql_schema;
mod parsers;
mod services;
pub(crate) const GENERATORS: &[super::Generator] = &[
    automation::GENERATOR,
    services::GENERATOR,
    gql_schema::GENERATOR,
    parsers::GENERATOR,
];
