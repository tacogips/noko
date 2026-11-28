use chrono::{DateTime, Datelike, Timelike};
use chrono_tz::Tz;

/// A parsed six-field schedule.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Schedule {
    pub(crate) seconds: u64,
    pub(crate) minutes: u64,
    pub(crate) hours: u32,
    pub(crate) days_of_month: u32,
    pub(crate) months: u16,
    pub(crate) days_of_week: u8,
    pub(crate) dom_restricted: bool,
    pub(crate) dow_restricted: bool,
}

impl Schedule {
    pub(crate) fn matches_date(&self, date: chrono::NaiveDate) -> bool {
        let dom = self.days_of_month & (1 << date.day()) != 0;
        let dow = self.days_of_week & (1 << date.weekday().num_days_from_sunday()) != 0;
        self.months & (1 << date.month()) != 0
            && match (self.dom_restricted, self.dow_restricted) {
                (true, true) => dom || dow,
                (true, false) => dom,
                (false, true) => dow,
                (false, false) => true,
            }
    }

    /// Test the local fields of an instant against this schedule.
    #[must_use]
    pub fn matches(&self, dt: DateTime<Tz>) -> bool {
        self.matches_date(dt.date_naive())
            && self.hours & (1 << dt.hour()) != 0
            && self.minutes & (1 << dt.minute()) != 0
            && self.seconds & (1 << dt.second()) != 0
    }
}
