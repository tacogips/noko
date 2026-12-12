pub mod cli_args;
pub mod config_paths;
pub mod cron;
pub mod flock;
pub mod fsafe;
pub mod httpx;
pub mod retry;
pub mod routine;

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    let mut entries = Vec::new();
    entries.extend_from_slice(cli_args::ENTRIES);
    entries.extend_from_slice(config_paths::ENTRIES);
    entries.extend_from_slice(cron::ENTRIES);
    entries.extend_from_slice(flock::ENTRIES);
    entries.extend_from_slice(fsafe::ENTRIES);
    entries.extend_from_slice(httpx::ENTRIES);
    entries.extend_from_slice(retry::ENTRIES);
    entries.extend_from_slice(routine::ENTRIES);
    entries
}
