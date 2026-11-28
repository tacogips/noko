//! Workflow scheduling delegates to the shared cron implementation.

use chrono::{DateTime, Utc};
use chrono_tz::Tz;
pub use noko_cron::{
    CronError, MAXIMUM_CATCH_UP_SECONDS, Schedule as CronExpression, expression_every,
};

/// Find the latest scheduled occurrence strictly before the supplied instant.
pub fn previous_occurrence(
    expression: &CronExpression,
    before: DateTime<Utc>,
    zone: Tz,
) -> Result<Option<DateTime<Utc>>, CronError> {
    Ok(expression.previous_occurrence(before, zone))
}
