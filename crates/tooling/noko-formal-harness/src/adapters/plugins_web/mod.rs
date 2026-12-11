mod collect;
mod strategy;

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    [collect::ENTRIES, strategy::ENTRIES].concat()
}
