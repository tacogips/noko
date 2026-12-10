pub(crate) mod page_ops;
pub mod pdf_graph_build;
pub mod pdf_graph_project;
mod read_cli;
mod write_number_tree;
pub mod write_prune;
pub mod write_trees;

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    [
        page_ops::ENTRIES,
        read_cli::ENTRIES,
        write_prune::ENTRIES,
        write_trees::ENTRIES,
    ]
    .concat()
}
