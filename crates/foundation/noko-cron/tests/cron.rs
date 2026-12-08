use chrono::{DateTime, Datelike, Duration, TimeZone, Timelike, Utc};
use chrono_tz::{
    America::{New_York, St_Johns},
    Asia::Tokyo,
    Tz, UTC,
};
use noko_cron::{CronError, Schedule, expression_every};
use proptest::prelude::*;

fn utc(s: &str) -> DateTime<Utc> {
    DateTime::parse_from_rfc3339(s).unwrap().with_timezone(&Utc)
}
fn prev(expr: &str, before: &str, zone: Tz) -> Option<DateTime<Utc>> {
    Schedule::parse(expr)
        .unwrap()
        .previous_occurrence(utc(before), zone)
}
fn brute(
    schedule: &Schedule,
    before: DateTime<Utc>,
    zone: Tz,
    seconds: i64,
) -> Option<DateTime<Utc>> {
    let start = before.timestamp() - i64::from(before.timestamp_subsec_nanos() == 0);
    (0..seconds).find_map(|n| {
        let t = Utc.timestamp_opt(start - n, 0).single().unwrap();
        schedule.matches(t.with_timezone(&zone)).then_some(t)
    })
}

#[test]
fn every_and_parser() {
    for s in ["15s", "15m", "6h", "30", "1s", "1m", "1h"] {
        Schedule::parse(&expression_every(s).unwrap()).unwrap();
    }
    for s in ["45s", "7m", "0m", "5d", "", "5h", "-1"] {
        assert_eq!(expression_every(s), Err(CronError::InvalidEveryShorthand));
    }
    for expr in [
        "* * * * *",
        "0 0 0 0 * *",
        "0 0 0 * * 8",
        "*/0 * * * * *",
        "4-2 * * * * *",
        "1,,2 * * * * *",
    ] {
        assert!(Schedule::parse(expr).is_err(), "{expr}");
    }
    assert!(
        Schedule::parse("0 0 9 1 10 2")
            .unwrap()
            .matches(utc("2026-10-27T09:00:00Z").with_timezone(&UTC))
    );
    assert!(
        Schedule::parse("0 0 9 1 10 2")
            .unwrap()
            .matches(utc("2026-10-01T09:00:00Z").with_timezone(&UTC))
    );
    assert!(
        Schedule::parse("0 0 0 * * 7")
            .unwrap()
            .matches(utc("2026-11-01T00:00:00Z").with_timezone(&UTC))
    );
}

#[test]
fn previous_edges() {
    assert_eq!(
        prev("0 0 9 * * *", "2026-10-27T12:00:00Z", UTC),
        Some(utc("2026-10-27T09:00:00Z"))
    );
    assert_eq!(
        prev("0 0 9 * * *", "2026-10-27T12:00:00Z", Tokyo),
        Some(utc("2026-10-27T00:00:00Z"))
    );
    assert_eq!(
        prev("* * * * * *", "2026-10-27T10:00:00Z", UTC),
        Some(utc("2026-10-27T09:59:59Z"))
    );
    assert_eq!(
        prev("* * * * * *", "2026-10-27T10:00:00.5Z", UTC),
        Some(utc("2026-10-27T10:00:00Z"))
    );
    assert_eq!(
        prev("0 30 2 * * *", "2026-03-08T12:00:00Z", New_York),
        Some(utc("2026-03-07T07:30:00Z"))
    );
    assert_eq!(
        prev("0 30 1 * * *", "2026-11-01T06:00:00Z", New_York),
        Some(utc("2026-11-01T05:30:00Z"))
    );
    assert_eq!(
        prev("0 30 1 * * *", "2026-11-01T07:00:00Z", New_York),
        Some(utc("2026-11-01T06:30:00Z"))
    );
    assert_eq!(
        prev("0 0 0 29 2 *", "2028-02-29T00:00:00Z", UTC),
        Some(utc("2024-02-29T00:00:00Z"))
    );
    assert_eq!(prev("0 0 0 31 2 *", "2028-02-29T12:00:00Z", UTC), None);
}

#[test]
fn st_johns_fold_matches_oracle() {
    for expr in ["0 0 0 * * 0", "0 30 23 * * 6"] {
        let sched = Schedule::parse(expr).unwrap();
        let before = utc("2010-11-07T05:00:00Z");
        assert_eq!(
            sched.previous_occurrence(before, St_Johns),
            brute(&sched, before, St_Johns, 48 * 3600)
        );
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(32))]
    #[test]
    fn previous_matches_brute(offset in 0i64..600, step in 1u32..10, zone_index in 0usize..4, transition in 0usize..3) {
        let zones = [UTC, Tokyo, New_York, St_Johns];
        let starts = [utc("2026-11-01T06:00:00Z"), utc("2026-03-08T07:00:00Z"), utc("2010-11-07T02:31:00Z")];
        let before = starts[transition] + Duration::seconds(offset);
        let sched = Schedule::parse(&format!("*/{step} * * * * *")).unwrap();
        prop_assert_eq!(sched.previous_occurrence(before, zones[zone_index]), brute(&sched, before, zones[zone_index], 120));
    }
}

#[test]
fn every_exact_expressions_and_matching() {
    for (input, expression, yes, no) in [
        (
            "15s",
            "*/15 * * * * *",
            "2026-01-01T00:00:15Z",
            Some("2026-01-01T00:00:14Z"),
        ),
        (
            "15m",
            "0 */15 * * * *",
            "2026-01-01T00:15:00Z",
            Some("2026-01-01T00:14:00Z"),
        ),
        (
            "6h",
            "0 0 */6 * * *",
            "2026-01-01T06:00:00Z",
            Some("2026-01-01T05:00:00Z"),
        ),
        (
            "30",
            "0 */30 * * * *",
            "2026-01-01T00:30:00Z",
            Some("2026-01-01T00:29:00Z"),
        ),
        ("1s", "* * * * * *", "2026-01-01T00:00:01Z", None),
        (
            "1m",
            "0 * * * * *",
            "2026-01-01T00:01:00Z",
            Some("2026-01-01T00:01:01Z"),
        ),
        (
            "1h",
            "0 0 * * * *",
            "2026-01-01T01:00:00Z",
            Some("2026-01-01T01:01:00Z"),
        ),
    ] {
        let actual = expression_every(input).unwrap();
        assert_eq!(actual, expression);
        let schedule = Schedule::parse(&actual).unwrap();
        assert!(schedule.matches(utc(yes).with_timezone(&UTC)), "{input}");
        if let Some(no) = no {
            assert!(!schedule.matches(utc(no).with_timezone(&UTC)), "{input}");
        } else {
            // Every second matches; there is no valid negative timestamp for 1s.
            assert!(schedule.matches(utc("2026-01-01T00:00:14Z").with_timezone(&UTC)));
        }
    }
    let dom_or_dow = Schedule::parse("0 0 9 1 10 2").unwrap();
    assert!(!dom_or_dow.matches(utc("2026-10-02T09:00:00Z").with_timezone(&UTC)));
    let sunday = Schedule::parse("0 0 0 * * 7").unwrap();
    assert!(!sunday.matches(utc("2026-11-02T00:00:00Z").with_timezone(&UTC)));
    let weekend = Schedule::parse("0 0 0 * * 5-7").unwrap();
    for day in [
        "2026-10-30T00:00:00Z",
        "2026-10-31T00:00:00Z",
        "2026-11-01T00:00:00Z",
    ] {
        assert!(weekend.matches(utc(day).with_timezone(&UTC)));
    }
    for day in ["2026-10-29T00:00:00Z", "2026-11-02T00:00:00Z"] {
        assert!(!weekend.matches(utc(day).with_timezone(&UTC)));
    }
}

#[test]
fn st_johns_cross_midnight_cutoffs() {
    for (expr, cutoff, expected) in [
        (
            "0 0 0 * * 0",
            "2010-11-07T02:45:00Z",
            "2010-11-07T02:30:00Z",
        ),
        (
            "0 0 0 * * 0",
            "2010-11-07T03:30:00Z",
            "2010-11-07T02:30:00Z",
        ),
        (
            "0 0 0 * * 0",
            "2010-11-07T03:30:00.5Z",
            "2010-11-07T03:30:00Z",
        ),
        (
            "0 0 0 * * 0",
            "2010-11-07T05:00:00Z",
            "2010-11-07T03:30:00Z",
        ),
        (
            "0 30 23 * * 6",
            "2010-11-07T02:45:00Z",
            "2010-11-07T02:00:00Z",
        ),
        (
            "0 30 23 * * 6",
            "2010-11-07T03:15:00Z",
            "2010-11-07T03:00:00Z",
        ),
        (
            "0 30 23 * * 6",
            "2010-11-07T05:00:00Z",
            "2010-11-07T03:00:00Z",
        ),
    ] {
        let schedule = Schedule::parse(expr).unwrap();
        let before = utc(cutoff);
        let result = schedule.previous_occurrence(before, St_Johns);
        assert_eq!(result, Some(utc(expected)), "{expr} {cutoff}");
        assert_eq!(
            result,
            brute(&schedule, before, St_Johns, 48 * 3600),
            "{expr} {cutoff}"
        );
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(32))]
    #[test]
    fn multi_field_previous_matches_brute(
        offset in -5400i64..5400, witness_age in 1i64..7200,
        zone_index in 0usize..4, transition in 0usize..3,
        minute_fixed in any::<bool>(), hour_fixed in any::<bool>(),
        day_mode in 0u8..4, fractional in any::<bool>(),
    ) {
        let zones = [UTC, Tokyo, New_York, St_Johns];
        let starts = [utc("2026-11-01T06:00:00Z"), utc("2026-03-08T07:00:00Z"), utc("2010-11-07T02:31:00Z")];
        let zone = zones[zone_index];
        let before = starts[transition] + Duration::seconds(offset)
            + Duration::milliseconds(if fractional { 500 } else { 0 });
        let witness = DateTime::from_timestamp(before.timestamp() - witness_age, 0).unwrap().with_timezone(&zone);
        let minute = if minute_fixed { witness.minute().to_string() } else { "*".into() };
        let hour = if hour_fixed { witness.hour().to_string() } else { "*".into() };
        let dom = if day_mode & 1 != 0 { witness.day().to_string() } else { "*".into() };
        let dow = if day_mode & 2 != 0 { witness.weekday().num_days_from_sunday().to_string() } else { "*".into() };
        let schedule = Schedule::parse(&format!("{} {minute} {hour} {dom} * {dow}", witness.second())).unwrap();
        let reference = brute(&schedule, before, zone, 7201);
        prop_assert!(reference.is_some());
        prop_assert_eq!(schedule.previous_occurrence(before, zone), reference);
    }
}

fn matches_on(expr: &str, day: &str) -> bool {
    Schedule::parse(expr)
        .unwrap()
        .matches(utc(&format!("{day}T00:00:00Z")).with_timezone(&UTC))
}

#[test]
fn complete_day_of_month_spellings_do_not_widen_the_weekday() {
    // 2026-11-02 is a Monday; 2026-11-03 is a Tuesday.
    for dom in ["*", "*/1", "1-31", "1/1", "1-15,16-31"] {
        let expr = format!("0 0 0 {dom} * 1");
        assert!(matches_on(&expr, "2026-11-02"), "{expr}");
        assert!(!matches_on(&expr, "2026-11-03"), "{expr}");
        assert_eq!(
            prev(&expr, "2026-11-08T00:00:00Z", UTC),
            Some(utc("2026-11-02T00:00:00Z")),
            "{expr}"
        );
    }
}

#[test]
fn complete_weekday_spellings_do_not_widen_the_day_of_month() {
    for dow in ["*", "*/1", "0-6", "0-7", "1-7", "0/1", "0-3,4-7"] {
        let expr = format!("0 0 0 15 * {dow}");
        assert!(matches_on(&expr, "2026-11-15"), "{expr}");
        assert!(!matches_on(&expr, "2026-11-16"), "{expr}");
    }
}

#[test]
fn partial_day_fields_still_combine_with_or() {
    // Excluding even one value keeps a field restricted.
    for expr in ["0 0 0 1-30 * 1", "0 0 0 */2 * 1"] {
        assert!(matches_on(expr, "2026-11-03"), "{expr}");
    }
    for expr in ["0 0 0 15 * 1-6", "0 0 0 15 * */2"] {
        // 2026-11-17 is a Tuesday matched only through the weekday.
        assert!(matches_on(expr, "2026-11-17"), "{expr}");
    }
}
