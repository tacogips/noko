pub mod cli_args;
pub mod config_paths;
pub mod cron;
pub mod flock;
pub mod fsafe;
pub mod httpx;
pub mod retry;
pub mod routine;

pub(crate) const GENERATORS: &[super::Generator] = &[
    cli_args::GENERATOR,
    config_paths::GENERATOR,
    cron::GENERATOR,
    flock::GENERATOR,
    fsafe::GENERATOR,
    httpx::GENERATOR,
    retry::GENERATOR,
    routine::GENERATOR,
];
