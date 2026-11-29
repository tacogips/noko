#![forbid(unsafe_code)]

use chrono::NaiveDate;
use noko_clock::Clock;
use noko_plugin_tiktok_core::error::TikTokError;

/// Validate the supported report interval against the injected UTC clock.
pub fn validate_report_dates(
    start: NaiveDate,
    end: NaiveDate,
    clock: &dyn Clock,
) -> Result<(), TikTokError> {
    let days = (end - start).num_days();
    if !(0..31).contains(&days) || end > clock.now().date_naive() {
        return Err(TikTokError::InvalidArgument(
            "invalid report date range".into(),
        ));
    }
    Ok(())
}

/// Resolve an allowed operation to its TikTok API path.
pub fn operation_path(operation: &str) -> Result<&'static str, TikTokError> {
    match operation {
        "advertisers.list" => Ok("oauth2/advertiser/get/"),
        "advertisers.get" => Ok("advertiser/info/"),
        "campaigns.list" => Ok("campaign/get/"),
        "adgroups.list" => Ok("adgroup/get/"),
        "ads.list" => Ok("ad/get/"),
        "reports.integrated" => Ok("report/integrated/get/"),
        _ => Err(TikTokError::InvalidArgument(
            "unknown read operation".into(),
        )),
    }
}

pub fn validate_pagination(page: u32, page_size: u32) -> Result<(), TikTokError> {
    if !(1..=1_000_000).contains(&page) || !(1..=1000).contains(&page_size) {
        return Err(TikTokError::InvalidArgument("invalid pagination".into()));
    }
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;
    use noko_clock::FakeClock;
    #[test]
    fn reports_are_bounded() {
        let clock = FakeClock::new(
            chrono::DateTime::parse_from_rfc3339("2026-01-31T12:00:00Z")
                .unwrap()
                .to_utc(),
        );
        let date = |day| NaiveDate::from_ymd_opt(2026, 1, day).unwrap();
        assert!(validate_report_dates(date(1), date(31), &clock).is_ok());
        assert!(
            validate_report_dates(
                NaiveDate::from_ymd_opt(2025, 12, 31).unwrap(),
                date(31),
                &clock
            )
            .is_err()
        );
        assert!(
            validate_report_dates(
                date(31),
                NaiveDate::from_ymd_opt(2026, 2, 1).unwrap(),
                &clock
            )
            .is_err()
        );
    }
}
