/// Errors returned when parsing cron expressions.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum CronError {
    #[error("cron expression must contain six fields")]
    InvalidFieldCount,
    #[error("invalid cron field value")]
    InvalidFieldValue,
    #[error("invalid cron range")]
    InvalidRange,
    #[error("invalid cron step")]
    InvalidStep,
    #[error("invalid every shorthand")]
    InvalidEveryShorthand,
}
