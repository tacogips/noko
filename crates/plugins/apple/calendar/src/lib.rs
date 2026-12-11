#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use chrono::{DateTime, Duration, FixedOffset, NaiveDate, NaiveDateTime, SecondsFormat};
use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_native::{CalendarEventDto, CalendarFilter, NativeCapabilities, ReminderDto};
use std::{fmt, str::FromStr};

fn invalid(message: &str) -> AppleError {
    AppleError::coded(ErrorCode::InvalidArgument, message)
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EventKitDateTime {
    AllDay(NaiveDate),
    Floating(NaiveDateTime),
    Zoned(DateTime<FixedOffset>),
}
impl FromStr for EventKitDateTime {
    type Err = AppleError;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        if let Ok(date) = NaiveDate::parse_from_str(s, "%Y-%m-%d") {
            return Ok(Self::AllDay(date));
        }
        if let Ok(date) = DateTime::parse_from_rfc3339(s) {
            return Ok(Self::Zoned(date));
        }
        NaiveDateTime::parse_from_str(s, "%Y-%m-%dT%H:%M:%S%.f")
            .map(Self::Floating)
            .map_err(|_| invalid("Invalid date and time"))
    }
}
impl fmt::Display for EventKitDateTime {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::AllDay(d) => write!(f, "{}", d.format("%Y-%m-%d")),
            Self::Floating(d) => write!(f, "{}", d.format("%Y-%m-%dT%H:%M:%S%.f")),
            Self::Zoned(d) => f.write_str(&d.to_rfc3339_opts(SecondsFormat::AutoSi, true)),
        }
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OccurrenceSelector {
    ThisEvent,
    FutureEvents,
    Series,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OccurrenceSelection {
    pub event: CalendarEventDto,
    pub target: OccurrenceSelector,
}
pub fn select_occurrence(
    series: &[CalendarEventDto],
    target: OccurrenceSelector,
    occurrence_date: Option<&str>,
) -> Result<OccurrenceSelection, AppleError> {
    let candidates: Vec<_> = series
        .iter()
        .filter(|e| occurrence_date.is_none_or(|date| e.start == date))
        .collect();
    if candidates.len() != 1 || (target != OccurrenceSelector::Series && occurrence_date.is_none())
    {
        return Err(AppleError::coded(
            ErrorCode::AmbiguousTarget,
            "Occurrence target is ambiguous",
        ));
    }
    Ok(OccurrenceSelection {
        event: candidates[0].clone(),
        target,
    })
}
pub type SearchWindow = (DateTime<chrono::Utc>, DateTime<chrono::Utc>);
pub fn plan_search_windows(
    start: DateTime<chrono::Utc>,
    end: DateTime<chrono::Utc>,
    max_window_days: u32,
) -> Result<Vec<SearchWindow>, AppleError> {
    if start > end || max_window_days == 0 {
        return Err(invalid("Invalid search window"));
    }
    let mut windows = Vec::new();
    let mut current = start;
    while current < end {
        let next = current
            .checked_add_signed(Duration::days(i64::from(max_window_days)))
            .unwrap_or(end)
            .min(end);
        windows.push((current, next));
        current = next;
    }
    Ok(windows)
}
#[derive(Debug, Clone, Default)]
pub struct Page {
    pub limit: usize,
    pub cursor: Option<String>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PageResult<T> {
    pub items: Vec<T>,
    pub next_cursor: Option<String>,
}
// The checksum detects accidental cursor changes and binds it to the query; it is
// not an authentication mechanism because this service has no host-provided key.
pub(crate) fn cursor_value(
    window: usize,
    offset: usize,
    filter: &CalendarFilter,
    limit: usize,
) -> String {
    let body = format!("{window}:{offset}");
    let context = format!(
        "{body}|{:?}|{:?}|{:?}|{limit}",
        filter.source, filter.start, filter.end
    );
    let digest = ring::digest::digest(&ring::digest::SHA256, context.as_bytes());
    let checksum = URL_SAFE_NO_PAD.encode(&digest.as_ref()[..12]);
    URL_SAFE_NO_PAD.encode(format!("{body}:{checksum}"))
}
pub(crate) fn query_windows(filter: &CalendarFilter) -> Result<Vec<CalendarFilter>, AppleError> {
    match (&filter.start, &filter.end) {
        (Some(start), Some(end)) => {
            let start = DateTime::parse_from_rfc3339(start)
                .map_err(|_| invalid("Search start must include an offset"))?
                .to_utc();
            let end = DateTime::parse_from_rfc3339(end)
                .map_err(|_| invalid("Search end must include an offset"))?
                .to_utc();
            Ok(plan_search_windows(start, end, 30)?
                .into_iter()
                .map(|(start, end)| CalendarFilter {
                    source: filter.source.clone(),
                    start: Some(start.to_rfc3339()),
                    end: Some(end.to_rfc3339()),
                })
                .collect())
        }
        _ => Ok(vec![filter.clone()]),
    }
}
pub(crate) fn paginate<T>(
    filter: &CalendarFilter,
    page: &Page,
    mut query: impl FnMut(&CalendarFilter) -> Result<Vec<T>, AppleError>,
) -> Result<PageResult<T>, AppleError> {
    if page.limit == 0 {
        return Err(invalid("Page limit must be positive"));
    }
    let windows = query_windows(filter)?;
    let (start_window, start_offset) = if let Some(cursor) = &page.cursor {
        let raw = URL_SAFE_NO_PAD
            .decode(cursor)
            .map_err(|_| invalid("Invalid cursor"))?;
        let text = std::str::from_utf8(&raw).map_err(|_| invalid("Invalid cursor"))?;
        let mut parts = text.split(':');
        let window: usize = parts
            .next()
            .ok_or_else(|| invalid("Invalid cursor"))?
            .parse()
            .map_err(|_| invalid("Invalid cursor"))?;
        let offset: usize = parts
            .next()
            .ok_or_else(|| invalid("Invalid cursor"))?
            .parse()
            .map_err(|_| invalid("Invalid cursor"))?;
        if parts.next().is_none()
            || parts.next().is_some()
            || window >= windows.len()
            || cursor_value(window, offset, filter, page.limit) != *cursor
        {
            return Err(invalid("Invalid cursor"));
        }
        (window, offset)
    } else {
        (0, 0)
    };
    let mut items = Vec::new();
    for (index, window) in windows.iter().enumerate().skip(start_window) {
        let entries = query(window)?;
        let offset = if index == start_window {
            start_offset
        } else {
            0
        };
        if offset > entries.len()
            || (page.cursor.is_some() && index == start_window && offset == entries.len())
        {
            return Err(invalid("Invalid cursor"));
        }
        for (position, item) in entries.into_iter().enumerate().skip(offset) {
            if items.len() == page.limit {
                return Ok(PageResult {
                    items,
                    next_cursor: Some(cursor_value(index, position, filter, page.limit)),
                });
            }
            items.push(item);
        }
    }
    Ok(PageResult {
        items,
        next_cursor: None,
    })
}
pub struct CalendarService<'a> {
    native: &'a dyn NativeCapabilities,
    config: &'a AppleConfig,
}
impl<'a> CalendarService<'a> {
    pub fn new(native: &'a dyn NativeCapabilities, config: &'a AppleConfig) -> Self {
        Self { native, config }
    }
    fn gate(&self) -> Result<(), AppleError> {
        if self.config.domains.calendar {
            Ok(())
        } else {
            Err(AppleError::coded(
                ErrorCode::DomainDisabled,
                "Calendar domain is disabled",
            ))
        }
    }
    pub fn sources(&self) -> Result<Vec<String>, AppleError> {
        self.gate()?;
        self.native.calendar_sources()
    }
    pub fn calendars(&self) -> Result<Vec<String>, AppleError> {
        self.gate()?;
        self.native.calendar_list()
    }
    pub fn events(
        &self,
        filter: &CalendarFilter,
        page: &Page,
    ) -> Result<PageResult<CalendarEventDto>, AppleError> {
        self.gate()?;
        paginate(filter, page, |window| self.native.calendar_events(window))
    }
    pub fn reminders(
        &self,
        filter: &CalendarFilter,
        page: &Page,
    ) -> Result<PageResult<ReminderDto>, AppleError> {
        self.gate()?;
        paginate(filter, page, |window| {
            self.native.calendar_reminders(window)
        })
    }
    pub fn save_event(&self, event: &CalendarEventDto) -> Result<CalendarEventDto, AppleError> {
        self.gate()?;
        self.native.calendar_save(event).map_err(write_failure)
    }
    pub fn remove_event(&self, id: &str) -> Result<(), AppleError> {
        self.gate()?;
        self.native.calendar_remove(id).map_err(write_failure)
    }
    pub fn save_reminder(&self, reminder: &ReminderDto) -> Result<ReminderDto, AppleError> {
        self.gate()?;
        self.native
            .calendar_save_reminder(reminder)
            .map_err(write_failure)
    }
    pub fn remove_reminder(&self, id: &str) -> Result<(), AppleError> {
        self.gate()?;
        self.native
            .calendar_remove_reminder(id)
            .map_err(write_failure)
    }
}
fn write_failure(error: AppleError) -> AppleError {
    if matches!(
        error.code(),
        ErrorCode::NativeFailure | ErrorCode::Timeout | ErrorCode::AppleEventTimeout
    ) {
        error
            .with_detail("writeOutcome", "unknown")
            .with_detail("retrySafe", "false")
            .with_detail("writeAttempts", "1")
    } else {
        error
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;
    use noko_plugin_apple_native::PermissionEntry;
    use proptest::prelude::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    struct Fake(AtomicUsize);
    impl NativeCapabilities for Fake {
        fn permissions_status(&self) -> Result<Vec<PermissionEntry>, AppleError> {
            Ok(vec![])
        }
        fn calendar_save(&self, _: &CalendarEventDto) -> Result<CalendarEventDto, AppleError> {
            self.0.fetch_add(1, Ordering::SeqCst);
            Err(AppleError::NativeFailure)
        }
        fn calendar_remove(&self, _: &str) -> Result<(), AppleError> {
            self.0.fetch_add(1, Ordering::SeqCst);
            Err(AppleError::NativeFailure)
        }
    }
    proptest! { #[test] fn windows_cover(days in 0i64..500, width in 1u32..100) {
        let start = chrono::Utc.timestamp_opt(0, 0).unwrap(); let end = start + Duration::days(days);
        let windows = plan_search_windows(start, end, width).unwrap(); let mut cursor = start;
        for (a, b) in windows { prop_assert_eq!(a, cursor); prop_assert!(b > a && b <= end); cursor = b; }
        prop_assert_eq!(cursor, end);
    } }
    #[test]
    fn pages_cross_windows_and_reject_changed_cursors() {
        let filter = CalendarFilter {
            source: Some("work".into()),
            start: Some("2026-01-01T00:00:00Z".into()),
            end: Some("2026-03-15T00:00:00Z".into()),
        };
        let query = |window: &CalendarFilter| Ok(vec![window.start.clone().unwrap()]);
        let first = paginate(
            &filter,
            &Page {
                limit: 1,
                cursor: None,
            },
            query,
        )
        .unwrap();
        let cursor = first.next_cursor.unwrap();
        let second = paginate(
            &filter,
            &Page {
                limit: 1,
                cursor: Some(cursor.clone()),
            },
            query,
        )
        .unwrap();
        let third = paginate(
            &filter,
            &Page {
                limit: 1,
                cursor: second.next_cursor,
            },
            query,
        )
        .unwrap();
        assert_ne!(first.items, second.items);
        assert_ne!(second.items, third.items);
        assert!(third.next_cursor.is_none());
        let decoded = URL_SAFE_NO_PAD.decode(cursor).unwrap();
        let changed = String::from_utf8(decoded)
            .unwrap()
            .replacen("1:0:", "2:0:", 1);
        let err = paginate(
            &filter,
            &Page {
                limit: 1,
                cursor: Some(URL_SAFE_NO_PAD.encode(changed)),
            },
            query,
        )
        .unwrap_err();
        assert_eq!(err.code(), ErrorCode::InvalidArgument);
        let changed_filter = CalendarFilter {
            source: Some("other".into()),
            ..filter
        };
        let cursor = cursor_value(1, 0, &changed_filter, 1);
        let mut changed_again = changed_filter.clone();
        changed_again.source = None;
        assert_eq!(
            paginate(
                &changed_again,
                &Page {
                    limit: 1,
                    cursor: Some(cursor)
                },
                query
            )
            .unwrap_err()
            .code(),
            ErrorCode::InvalidArgument
        );
    }
    #[test]
    fn reminder_pages_cross_adjacent_windows_without_duplicates() {
        struct Windowed;
        impl NativeCapabilities for Windowed {
            fn permissions_status(&self) -> Result<Vec<PermissionEntry>, AppleError> {
                Ok(vec![])
            }
            fn calendar_reminders(
                &self,
                filter: &CalendarFilter,
            ) -> Result<Vec<ReminderDto>, AppleError> {
                let start = DateTime::parse_from_rfc3339(filter.start.as_deref().unwrap()).unwrap();
                let end = DateTime::parse_from_rfc3339(filter.end.as_deref().unwrap()).unwrap();
                Ok([
                    ("first", "2026-01-15T00:00:00Z"),
                    ("boundary", "2026-01-31T00:00:00Z"),
                ]
                .into_iter()
                .filter_map(|(id, date)| {
                    let date = DateTime::parse_from_rfc3339(date).unwrap();
                    (date >= start && date < end).then(|| ReminderDto {
                        id: id.into(),
                        ..Default::default()
                    })
                })
                .collect())
            }
        }
        let config = AppleConfig::default();
        let service = CalendarService::new(&Windowed, &config);
        let filter = CalendarFilter {
            start: Some("2026-01-01T00:00:00Z".into()),
            end: Some("2026-03-01T00:00:00Z".into()),
            source: None,
        };
        let first = service
            .reminders(
                &filter,
                &Page {
                    limit: 1,
                    cursor: None,
                },
            )
            .unwrap();
        let second = service
            .reminders(
                &filter,
                &Page {
                    limit: 1,
                    cursor: first.next_cursor,
                },
            )
            .unwrap();
        assert_eq!(first.items[0].id, "first");
        assert_eq!(second.items[0].id, "boundary");
        assert!(second.next_cursor.is_none());
    }
    #[test]
    fn dates_and_occurrences() {
        for value in [
            "2026-01-02",
            "2026-01-02T12:34:56",
            "2026-01-02T12:34:56+09:00",
        ] {
            let parsed: EventKitDateTime = value.parse().unwrap();
            assert_eq!(parsed.to_string(), value);
        }
        let event = CalendarEventDto {
            start: "date".into(),
            ..Default::default()
        };
        assert!(
            select_occurrence(
                std::slice::from_ref(&event),
                OccurrenceSelector::ThisEvent,
                None
            )
            .is_err()
        );
        assert_eq!(
            select_occurrence(
                std::slice::from_ref(&event),
                OccurrenceSelector::ThisEvent,
                Some("date")
            )
            .unwrap()
            .event,
            event
        );
        assert!(
            select_occurrence(&[event.clone(), event], OccurrenceSelector::Series, None).is_err()
        );
    }
    #[test]
    fn writes_once_and_annotate() {
        let fake = Fake(AtomicUsize::new(0));
        let config = AppleConfig::default();
        let svc = CalendarService::new(&fake, &config);
        for error in [
            svc.save_event(&CalendarEventDto::default()).unwrap_err(),
            svc.remove_event("x").unwrap_err(),
        ] {
            let AppleError::Coded { details, .. } = error else {
                panic!("missing details")
            };
            assert_eq!(
                details.get("writeOutcome").map(String::as_str),
                Some("unknown")
            );
            assert_eq!(details.get("writeAttempts").map(String::as_str), Some("1"));
        }
        assert_eq!(fake.0.load(Ordering::SeqCst), 2);
    }
}
