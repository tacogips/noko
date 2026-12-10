pub mod page_ops;
pub mod read_cli;
pub mod write_prune;
pub mod write_trees;

pub(crate) const GENERATORS: &[super::Generator] = &[
    page_ops::GENERATOR,
    read_cli::GENERATOR,
    write_prune::GENERATOR,
    write_trees::GENERATOR,
];
