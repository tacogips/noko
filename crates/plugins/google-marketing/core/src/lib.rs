#![forbid(unsafe_code)]

pub mod ads;
pub mod catalog;
pub mod config;
pub mod http;

#[cfg(unix)]
pub use noko_google_auth::storage::FsafePrivateStorage;

/// Compile-time capability represented by a binary.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MarketingMode {
    Reader,
    Writer,
    Deleter,
    Admin,
}

/// Marketing API product.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Product {
    GoogleAds,
    AdSense,
    AdMob,
    AnalyticsData,
    SearchConsole,
}

/// Requested mutation phase.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Action {
    Plan,
    Validate,
    Apply,
}

/// Failure to satisfy a local safety precondition.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum PolicyError {
    #[error("customer confirmation does not match")]
    CustomerConfirmation,
    #[error("resource confirmation does not match")]
    ResourceConfirmation,
    #[error("budget exceeds the permitted maximum")]
    BudgetExceeded,
    #[error("action is not supported")]
    UnsupportedAction,
    #[error("resource name does not belong to the customer")]
    InvalidResource,
}

/// Largest permitted campaign budget in micros.
pub const MAX_CAMPAIGN_BUDGET_MICROS: u64 = 500_000_000;
