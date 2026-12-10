mod instagram;
mod meta_journal;
mod meta_policy;
mod threads;
mod tik_tok;
mod x_core;
mod x_read_guards;
mod x_write;

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    [
        instagram::ENTRIES,
        meta_journal::ENTRIES,
        meta_policy::ENTRIES,
        threads::ENTRIES,
        tik_tok::ENTRIES,
        x_core::ENTRIES,
        x_write::ENTRIES,
        x_read_guards::ENTRIES,
    ]
    .concat()
}
