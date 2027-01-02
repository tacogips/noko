#+test
package eventschedules

import "core:testing"
import oc "../occurrence"

// Expected instants are written as literal text and decoded by the strict
// instant parser. The exhaustive oracle enumerates seconds with its own
// calendar walk.

@(private = "file")
at :: proc(t: ^testing.T, text: string) -> i64 {
	instant, err := oc.parse_instant(text)
	testing.expect_value(t, err, oc.Error.None)
	return instant.secs
}

@(private = "file")
expect_next :: proc(t: ^testing.T, expr, now, want: string, loc := #caller_location) {
	schedule, ok := parse(expr)
	testing.expect(t, ok, expr, loc = loc)
	second, found, representable := next_fire(schedule, false, at(t, now))
	testing.expect(t, representable, expr, loc = loc)
	if want == "" {
		testing.expect(t, !found, expr, loc = loc)
		return
	}
	testing.expect(t, found, expr, loc = loc)
	testing.expect_value(t, second, at(t, want), loc = loc)
}

@(test)
test_second_boundaries :: proc(t: ^testing.T) {
	expect_next(t, "0 * * * * *", "2026-03-01T11:59:59Z", "2026-03-01T12:00:00Z")
	expect_next(t, "0 * * * * *", "2026-03-01T12:00:00Z", "2026-03-01T12:01:00Z")
	expect_next(t, "0 * * * * *", "2026-03-01T12:00:01Z", "2026-03-01T12:01:00Z")
	expect_next(t, "0 * * * * *", "2026-03-01T00:00:00Z", "2026-03-01T00:01:00Z")
	expect_next(t, "0 0 0 1 1 *", "2026-12-31T23:59:59Z", "2027-01-01T00:00:00Z")
	expect_next(t, "59 59 23 * * *", "2026-12-31T23:59:59Z", "2027-01-01T23:59:59Z")
}

@(test)
test_skipped_dates_and_leap_days :: proc(t: ^testing.T) {
	expect_next(t, "0 0 0 31 * *", "2026-03-31T00:00:00Z", "2026-05-31T00:00:00Z")
	expect_next(t, "0 0 0 31 4 *", "2026-01-01T00:00:00Z", "")
	expect_next(t, "0 0 0 29 2 *", "2024-02-29T00:00:00Z", "2028-02-29T00:00:00Z")
	expect_next(t, "0 0 0 29 2 *", "2096-03-01T00:00:00Z", "2104-02-29T00:00:00Z")
	expect_next(t, "0 0 0 30 2 *", "2026-01-01T00:00:00Z", "")
}

@(test)
test_weekdays_ranges_and_steps :: proc(t: ^testing.T) {
	// 2026-03-01 is a Sunday.
	expect_next(t, "0 0 0 * * 0", "2026-02-28T00:00:00Z", "2026-03-01T00:00:00Z")
	expect_next(t, "0 0 0 * * 7", "2026-02-28T00:00:00Z", "2026-03-01T00:00:00Z")
	// Both restricted is OR: Monday 2 March precedes the 5th.
	expect_next(t, "0 0 0 5 * 1", "2026-03-01T00:00:00Z", "2026-03-02T00:00:00Z")
	expect_next(t, "0 0 0 2 * 5", "2026-03-01T00:00:00Z", "2026-03-02T00:00:00Z")
	// Explicit full ranges are unrestricted.
	expect_next(t, "0 0 0 1-31 * 1", "2026-03-02T00:00:00Z", "2026-03-09T00:00:00Z")
	expect_next(t, "0 0 0 5 * 0-6", "2026-03-01T00:00:00Z", "2026-03-05T00:00:00Z")
	expect_next(t, "5/20,7 * * * * *", "2026-03-01T00:00:05Z", "2026-03-01T00:00:07Z")
	expect_next(t, "5/20,7 * * * * *", "2026-03-01T00:00:07Z", "2026-03-01T00:00:25Z")
	expect_next(t, "0\u00a00\t0  * * *", "2026-03-01T00:00:00Z", "2026-03-02T00:00:00Z")
}

@(test)
test_malformed_expressions :: proc(t: ^testing.T) {
	for expr in ([]string {
			"", "* * * * *", "* * * * * * *", "60 * * * * *", "* 60 * * * *", "* * 24 * * *", "* * * 0 * *", "* * * * 13 *",
			"* * * * * 8", "*/0 * * * * *", "*/ * * * * *", "*/1/1 * * * * *", "5-4 * * * * *", "1,,2 * * * * *", "+1 * * * * *",
			"-1 * * * * *", "4294967296 * * * * *", "* * * * jan *", "@daily", "1- * * * * *",
		}) {
		_, ok := parse(expr)
		testing.expect(t, !ok, expr)
	}
}

@(test)
test_horizon_and_extremes :: proc(t: ^testing.T) {
	testing.expect_value(t, HORIZON, i64(10 * 366 * 24 * 60 * 60))
	testing.expect(t, !within_horizon(100, 100))
	testing.expect(t, within_horizon(100, 101))
	testing.expect(t, within_horizon(100, 100 + HORIZON))
	testing.expect(t, !within_horizon(100, 100 + HORIZON + 1))
	testing.expect(t, !within_horizon(100, 99))
	testing.expect(t, !within_horizon(min(i64), max(i64)))
	schedule, ok := parse("* * * * * *")
	testing.expect(t, ok)
	for now in ([]i64{min(i64), max(i64), MIN_SECOND - 1, MAX_SECOND + 1, MAX_SECOND}) {
		_, hit, answered := next_fire(schedule, false, now)
		testing.expect(t, !hit && !answered)
	}
	second, found, representable := next_fire(schedule, false, -1)
	testing.expect(t, found && representable)
	testing.expect_value(t, second, i64(0))
	_, found, representable = next_fire(schedule, true, max(i64))
	testing.expect(t, !found && representable)
}

// Short windows enumerated second by second against the search.
@(test)
test_exhaustive_window :: proc(t: ^testing.T) {
	exprs := []string{"*/7 */3 * * * *", "0 59 23 * * *", "30 0 0 29 2 *", "0 0 0 1 3 *"}
	starts := []string{"2024-02-28T23:55:00Z", "2025-12-31T23:58:00Z", "2024-02-28T23:59:55Z"}
	for expr in exprs {
		s, ok := parse(expr)
		testing.expect(t, ok)
		for start in starts {
			now := at(t, start)
			for offset in ([]i64{0, 1, 59, 299, 300}) {
				from := now + offset
				want, hit := i64(0), false
				for c in from + 1 ..= from + 3 * oc.DAY {
					day := oc.floor_div(c, oc.DAY)
					sod := c - day * oc.DAY
					_, month, date := oc.civil_from_days(day)
					if s.months & (1 << u64(month)) != 0 && s.days_of_month & (1 << u64(date)) != 0 &&
					   s.hours & (1 << u64(sod / 3600)) != 0 && s.minutes & (1 << u64(sod / 60 % 60)) != 0 && s.seconds & (1 << u64(sod % 60)) != 0 {
						want, hit = c, true
						break
					}
				}
				second, found, representable := next_fire(s, false, from)
				testing.expect(t, representable)
				if hit {
					testing.expect(t, found, expr)
					testing.expect_value(t, second, want)
				} else {
					testing.expect(t, !found || second > from + 3 * oc.DAY, expr)
				}
			}
		}
	}
}

@(private = "file")
mixed :: proc() -> [4]Source {
	return {
		{kind = .Cron, id = "b", schedule = "0 * * * * *"},
		{kind = .Webhook, id = "w"},
		{kind = .Cron, id = "a", schedule = "0 0 * * * *", paused = true, overlap = .Queue},
		{kind = .File_Change, id = "f"},
	}
}

@(test)
test_selection_and_cancel :: proc(t: ^testing.T) {
	sources := mixed()
	listed: [4]bool
	for source, i in sources {
		listed[i] = selected(source, "", false)
	}
	testing.expect_value(t, listed, [4]bool{true, false, true, false})
	decision, index := cancel_decide(sources[:], "b")
	testing.expect_value(t, decision, Cancel.Pause)
	testing.expect_value(t, index, 0)
	decision, index = cancel_decide(sources[:], "a")
	testing.expect_value(t, decision, Cancel.Already_Paused)
	testing.expect_value(t, index, 2)
	for id in ([]string{"w", "f", "B", "b ", "", "missing"}) {
		decision, _ = cancel_decide(sources[:], id)
		testing.expect_value(t, decision, Cancel.Not_Found)
	}
	after := mixed()
	testing.expect(t, !only_pause_changed(sources[:], after[:], 0))
	after[0].paused = true
	testing.expect(t, only_pause_changed(sources[:], after[:], 0))
	after[2].paused = false
	testing.expect(t, !only_pause_changed(sources[:], after[:], 0))
	row, ok := row_of(sources[2], 0)
	testing.expect(t, ok && !row.has_next && row.paused && row.overlap == .Queue)
}

@(test)
test_admission_and_commit :: proc(t: ^testing.T) {
	root := File_Meta{is_dir = true, owner = 501, caller = 501, mode = 0o700, links = 2}
	file := File_Meta{is_regular = true, owner = 501, caller = 501, mode = 0o600, links = 1}
	testing.expect(t, root_admitted(root) && file_admitted(file))
	bad := root
	bad.owner = 0
	testing.expect(t, !root_admitted(bad))
	bad = root
	bad.mode = 0o750
	testing.expect(t, !root_admitted(bad))
	bad = file
	bad.owner = 502
	testing.expect(t, !file_admitted(bad))
	bad = file
	bad.mode = 0o644
	testing.expect(t, !file_admitted(bad))
	bad = file
	bad.links = 2
	testing.expect(t, !file_admitted(bad))
	bad = file
	bad.is_regular = false
	testing.expect(t, !file_admitted(bad))
	for mask in 0 ..< 16 {
		current := snapshot_current(mask & 1 != 0, mask & 2 != 0, mask & 4 != 0, mask & 8 != 0)
		testing.expect_value(t, current, mask == 15)
	}
	testing.expect_value(t, commit_outcome(false, true), Commit.Refused)
	testing.expect_value(t, commit_outcome(true, false), Commit.Durability_Unknown)
	testing.expect_value(t, commit_outcome(true, true), Commit.Durable)
}

@(test)
test_validation_messages :: proc(t: ^testing.T) {
	sources := []Source {
		{kind = .Cron, id = "a", schedule = "bad"},
		{kind = .Webhook, id = "a", has_overlap = true},
		{kind = .Custom, id = "c"},
		{kind = .Webhooky, id = "h", fetch_uuid = "bad!"},
	}
	templates := []string{"{{ event.payload.x }} {{nope}}", "{{event.id"}
	rules := []Rule{{id = "r", source = "a", workflow = "w", templates = templates}, {id = "r", source = "z", workflow = "w"}}
	cfg := Config{sources = sources, rules = rules, env_names = []string{"OK_1", "1BAD"}}
	buf: [1024]u8
	report := Report{buf = buf[:]}
	testing.expect(t, !validate(&cfg, "relative", &report))
	testing.expect_value(
		t,
		report_text(&report),
		"event root must be absolute; invalid cron schedule; duplicate source id: a; overlapPolicy is only valid for cron sources; " +
		"unsupported source kind; invalid webhooky source configuration; unresolved template reference: nope; unclosed template reference; " +
		"duplicate rule id: r; unknown source: z; invalid environment name: 1BAD",
	)
}
