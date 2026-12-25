#+test
package taskreconcile

import "core:testing"

@(private = "file")
NOW :: Instant{200, 0}

@(private = "file")
eligible :: proc() -> Facts {
	return {
		found = true, expiry_valid = true, expires = {150, 0}, now = NOW, consistent = true,
		task_fence = 3, lease_fence = 4, version = 1, has_launch = true, session_readable = true,
	}
}

@(test)
fence_exceeds_both_and_version_advances_once :: proc(t: ^testing.T) {
	testing.expect_value(t, decide(eligible()), Decision{fence = 5, version = 2})
	f := eligible()
	f.task_fence, f.lease_fence = 9, 2
	testing.expect_value(t, decide(f), Decision{fence = 10, version = 2})
	f.task_fence = MAX_COUNTER
	testing.expect_value(t, decide(f).refusal, Refusal.Fence_Overflow)
	f = eligible()
	f.version = MAX_COUNTER
	testing.expect_value(t, decide(f).refusal, Refusal.Version_Overflow)
	f = eligible()
	f.lease_fence = -1
	testing.expect_value(t, decide(f).refusal, Refusal.Bad_Counter)
}

@(test)
every_missing_guard_refuses :: proc(t: ^testing.T) {
	cases := []struct {
		change: proc(f: ^Facts),
		want:   Refusal,
	}{
		{proc(f: ^Facts) {f.found = false}, .Not_Found},
		{proc(f: ^Facts) {f.expiry_valid = false}, .Bad_Expiry},
		{proc(f: ^Facts) {f.expires = f.now}, .Not_Expired},
		{proc(f: ^Facts) {f.consistent = false}, .Inconsistent},
		{proc(f: ^Facts) {f.has_launch = false}, .Missing_Launch},
		{proc(f: ^Facts) {f.session_readable = false}, .Session_Unreadable},
		{proc(f: ^Facts) {f.session_terminal = true}, .Session_Unfenceable},
		{proc(f: ^Facts) {f.session_future = true}, .Session_Unfenceable},
		{proc(f: ^Facts) {f.linked_child = true}, .Claim_Conflict},
		{proc(f: ^Facts) {f.pending_cancel = true}, .Cancellation_Pending},
		{proc(f: ^Facts) {f.pending_handover = true}, .Cancellation_Pending},
	}
	for c in cases {
		f := eligible()
		c.change(&f)
		testing.expect_value(t, decide(f), Decision{refusal = c.want})
	}
}

@(test)
instants_compare_offsets_and_format :: proc(t: ^testing.T) {
	utc, a := parse_rfc3339("2026-01-02T03:04:05Z")
	offset, b := parse_rfc3339("2026-01-02T12:04:05+09:00")
	later, c := parse_rfc3339("2026-01-02T03:04:05.000000001+00:00")
	testing.expect(t, a && b && c)
	testing.expect_value(t, offset, utc)
	testing.expect(t, before(utc, later) && !before(later, utc) && !before(utc, offset))
	buf: [TIMESTAMP_BYTES]u8
	testing.expect_value(t, format_rfc3339(utc, .Auto, &buf), "2026-01-02T03:04:05Z")
	testing.expect_value(t, format_rfc3339(utc, .Millis, &buf), "2026-01-02T03:04:05.000Z")
	testing.expect_value(t, format_rfc3339(later, .Auto, &buf), "2026-01-02T03:04:05.000000001Z")
	testing.expect_value(t, format_rfc3339({-1, 0}, .Auto, &buf), "1969-12-31T23:59:59Z")
	for bad in ([]string{"", "2026-02-29T00:00:00Z", "2026-01-02T03:04:05", "2026-01-02T24:00:00Z",
		"2026-01-02T03:04:05.Z", "2026-01-02T03:04:05Zx", "2026-01-02"}) {
		_, ok := parse_rfc3339(bad)
		testing.expect(t, !ok, bad)
	}
}

@(test)
output_and_config_text :: proc(t: ^testing.T) {
	out := render_sessions({"a", "q\"\\\n\x01é"}, context.temp_allocator)
	testing.expect_value(t, out, `["a","q\"\\\n\u0001é"]`)
	testing.expect_value(t, render_sessions({}, context.temp_allocator), "[]")

	value, found, ok := config_database("[tools]\ndatabase = \"/no/pe\"\n[paths]\n database = \"/x/y.db\" # c\n")
	testing.expect(t, ok && found)
	testing.expect_value(t, value, "/x/y.db")
	_, found, ok = config_database("[paths]\nevent_root = \"/e\"\n")
	testing.expect(t, ok && !found)
	_, _, ok = config_database("[paths]\ndatabase = \"/x\\u0041/y\"\n")
	testing.expect(t, !ok)

	testing.expect(t, database_path_ok("/a/b"))
	for bad in ([]string{"", "a/b", "/a", "/a/", "/a/../b", "/."}) {
		testing.expect(t, !database_path_ok(bad), bad)
	}
}
