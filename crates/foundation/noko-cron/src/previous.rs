use crate::{SEARCH_HORIZON_YEARS, Schedule};
use chrono::{DateTime, Datelike, Duration, LocalResult, NaiveDate, TimeZone, Utc};
use chrono_tz::Tz;

fn lower_bound(before: DateTime<Utc>, zone: Tz) -> Option<DateTime<Utc>> {
    let local = before.with_timezone(&zone).naive_local();
    let year = local.year().checked_sub(SEARCH_HORIZON_YEARS)?;
    let date = NaiveDate::from_ymd_opt(year, local.month(), local.day())
        .or_else(|| NaiveDate::from_ymd_opt(year, local.month(), 28))?;
    let mut wall = date.and_time(local.time());
    // A gap is resolved to the first valid local instant, preserving nanoseconds.
    loop {
        match zone.from_local_datetime(&wall) {
            LocalResult::Single(dt) => return Some(dt.with_timezone(&Utc)),
            LocalResult::Ambiguous(a, b) => return Some(a.min(b).with_timezone(&Utc)),
            LocalResult::None => wall = wall.checked_add_signed(Duration::seconds(1))?,
        }
    }
}

impl Schedule {
    /// Find the latest matching whole second strictly before `before`.
    #[must_use]
    pub fn previous_occurrence(&self, before: DateTime<Utc>, zone: Tz) -> Option<DateTime<Utc>> {
        let hi = before
            .timestamp()
            .checked_sub(i64::from(before.timestamp_subsec_nanos() == 0))?;
        let lower = lower_bound(before, zone)?;
        let lo = lower
            .timestamp()
            .checked_add(i64::from(lower.timestamp_subsec_nanos() != 0))?;
        if hi < lo {
            return None;
        }
        // All IANA offsets lie strictly within 24 hours. Enumerating the extra
        // local days and retaining the maximum UTC candidate handles folds,
        // including transitions that cross a local date boundary.
        let mut date = DateTime::from_timestamp(hi, 0)?
            .date_naive()
            .checked_add_days(chrono::Days::new(1))?;
        let end = DateTime::from_timestamp(lo, 0)?
            .date_naive()
            .checked_sub_days(chrono::Days::new(1))?;
        let mut best: Option<i64> = None;
        loop {
            if self.matches_date(date) {
                for h in (0..24).rev().filter(|h| self.hours & (1 << h) != 0) {
                    for m in (0..60).rev().filter(|m| self.minutes & (1 << m) != 0) {
                        for s in (0..60).rev().filter(|s| self.seconds & (1 << s) != 0) {
                            let wall = date.and_hms_opt(h, m, s)?;
                            let naive_sec = wall.and_utc().timestamp();
                            if best.is_some_and(|b| naive_sec.saturating_add(86_400) < b) {
                                break;
                            }
                            let candidates = match zone.from_local_datetime(&wall) {
                                LocalResult::Single(t) => [Some(t), None],
                                LocalResult::Ambiguous(a, b) => [Some(a), Some(b)],
                                LocalResult::None => [None, None],
                            };
                            for candidate in candidates.into_iter().flatten() {
                                let t = candidate.timestamp();
                                if t >= lo && t <= hi && best.is_none_or(|b| t > b) {
                                    best = Some(t);
                                }
                            }
                        }
                    }
                }
            }
            if date <= end {
                break;
            }
            if let Some(b) = best {
                let latest_possible = date
                    .and_hms_opt(0, 0, 0)?
                    .and_utc()
                    .timestamp()
                    .saturating_add(86_400);
                if latest_possible <= b {
                    break;
                }
            }
            date = date.pred_opt()?;
        }
        best.and_then(|t| DateTime::from_timestamp(t, 0))
    }
}
