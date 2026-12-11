mod anydoc;
mod anydoc_parsers;
mod s3_backend;
mod s3_backend_fs;
mod s3_gateway;
mod s3_protocol;

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    [
        anydoc::ENTRIES,
        anydoc_parsers::ENTRIES,
        s3_backend::ENTRIES,
        s3_backend_fs::ENTRIES,
        s3_gateway::ENTRIES,
        s3_protocol::ENTRIES,
    ]
    .concat()
}
