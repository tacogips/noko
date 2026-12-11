mod automation;
mod gql_schema;
mod parsers;
mod services;

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    [
        automation::ENTRIES,
        services::ENTRIES,
        gql_schema::ENTRIES,
        parsers::ENTRIES,
    ]
    .concat()
}
