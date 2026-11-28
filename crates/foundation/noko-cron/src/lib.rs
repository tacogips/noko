//! Six-field cron schedules and timezone-aware occurrence search.
mod error;
mod parse;
mod previous;
mod schedule;

pub use error::CronError;
pub use parse::expression_every;
pub use schedule::Schedule;

/// Maximum catch-up interval, in seconds.
pub const MAXIMUM_CATCH_UP_SECONDS: u64 = 3600;
/// Calendar years searched for a previous occurrence.
pub const SEARCH_HORIZON_YEARS: i32 = 9;
