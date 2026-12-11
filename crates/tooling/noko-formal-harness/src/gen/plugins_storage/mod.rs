mod anydoc;
mod anydoc_parsers;
mod s3_backend;
mod s3_gateway;
mod s3_protocol;
pub(crate) const GENERATORS: &[super::Generator] = &[
    anydoc::GENERATOR,
    anydoc_parsers::GENERATOR,
    s3_backend::GENERATOR,
    s3_gateway::GENERATOR,
    s3_protocol::GENERATOR,
];
