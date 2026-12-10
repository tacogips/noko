use crate::adapter::{AdapterEntry, AdapterKind, Exemption};

pub const ENTRIES: &[AdapterEntry] = &[AdapterEntry {
    module: "Core.MemorySearch",
    function: "charge",
    kind: AdapterKind::Exempt(Exemption::NeedsHook {
        crate_name: "noko-memory",
        item: "noko_memory::store::records::MemoryStore::query_records_inner",
        why: "noko_memory::store::records::MemoryStore::query_records_inner: Byte charging is inline in a transactional SQLite query loop and enforces a row cap with errors unlike the model; exposing the modeled charge requires separating query I/O and reconciling semantics.",
    }),
}];
