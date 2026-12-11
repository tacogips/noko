mod resend;
mod webhooky;

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    resend::ENTRIES
        .iter()
        .chain(webhooky::ENTRIES)
        .cloned()
        .collect()
}
