#+test
package cachepolicy

import "core:testing"

@(private = "file")
encoded :: proc(source: string) -> string {
	value, ok := parse(source, context.temp_allocator)
	if !ok {
		return "refused"
	}
	return canonical(value, context.temp_allocator)
}

// The Rust revision_matches_swift_json_encoder_golden vector.
@(test)
revision_golden :: proc(t: ^testing.T) {
	payload := encoded(`{"line":"x\n/y\u0001"}`)
	testing.expect_value(t, payload, `{"line":"x\n/y\u0001"}`)
	ms, ok := parse_rfc3339("2023-11-15T07:13:20+09:00")
	testing.expect(t, ok)
	testing.expect_value(t, format_ms(ms, context.temp_allocator), "2023-11-14T22:13:20.000Z")
	document := `{"fetchedAt":"2023-11-14T22:13:20.000Z","key":"é/\"","payload":{"line":"x\n/y\u0001"}}`
	got := content_revision("scope", document)
	testing.expect_value(t, string(got[:]), "8265d0f3c9646c182a5012d7f60ea478b359debcca49a83592a6ca02d26cb8ea")
	other := content_revision("scopf", document)
	testing.expect(t, string(other[:]) != string(got[:]))
}

@(test)
canonical_numbers_and_order :: proc(t: ^testing.T) {
	testing.expect_value(t, encoded(`{"z":0,"a":{"z":1,"a":2},"z":null}`), `{"a":{"a":2,"z":1},"z":null}`)
	testing.expect_value(t, encoded(`[1.0,-0.0,0.5,1e20,1e-5,0.0001,100,18446744073709551615]`), `[1,-0,0.5,1e+20,1e-05,0.0001,100,18446744073709551615]`)
	testing.expect_value(t, encoded(`[123.456,-2.5e-7,9007199254740992.0]`), `[123.456,-2.5e-07,9007199254740992]`)
	testing.expect_value(t, encoded(`"\ud83d\ude00"`), `"😀"`)
	for bad in ([]string{`01`, `1.`, `{"a":1,}`, `"\ud800"`, `[1] x`, `1e999`, "\"\x01\""}) {
		testing.expectf(t, encoded(bad) == "refused", "admitted %q", bad)
	}
}

@(test)
timestamps_refuse_malformed :: proc(t: ^testing.T) {
	for bad in ([]string{"", "2023-02-29T00:00:00Z", "2023-11-14", "2023-11-14T22:13:20", "2023-11-14T22:13:20.Z", "2023-11-14T24:00:00Z"}) {
		_, ok := parse_rfc3339(bad)
		testing.expectf(t, !ok, "admitted %q", bad)
	}
	ms, ok := parse_rfc3339("2024-02-29T00:00:00.1239Z")
	testing.expect(t, ok)
	testing.expect_value(t, format_ms(ms, context.temp_allocator), "2024-02-29T00:00:00.123Z")
}

@(test)
expiry_boundary :: proc(t: ^testing.T) {
	testing.expect(t, expired(1000, 4000, 3))
	testing.expect(t, !expired(1000, 3999, 3))
	testing.expect(t, !fetched_admissible(-1, 10, 1))
	testing.expect(t, !fetched_admissible(11, 10, 1))
	testing.expect(t, fetched_admissible(10, 10, 1))
}

// Binary scope then key order is the rank order the proof assumes.
@(test)
victim_order :: proc(t: ^testing.T) {
	rows := []Row_Rank {
		{seq = 0, scope = "b", key = "a", bytes = 1},
		{seq = 0, scope = "a", key = "b", bytes = 1},
		{seq = 0, scope = "a", key = "B", bytes = 1},
		{seq = 0, scope = "a", key = "A", bytes = 1, protected = true},
	}
	index, decision := next_victim(rows, 4, 3)
	testing.expect_value(t, decision, Eviction.Evict)
	testing.expect_value(t, index, 2)
	_, at := next_victim(rows, 3, 3)
	testing.expect_value(t, at, Eviction.Within)
	_, full := next_victim(rows[3:], 2, 1)
	testing.expect_value(t, full, Eviction.Protected_Full)
}

@(test)
revision_checks :: proc(t: ^testing.T) {
	testing.expect_value(t, check_revision(false, "", "a", true), Check.Skip)
	testing.expect_value(t, check_revision(false, "", "a", false), Check.Conflict)
	testing.expect_value(t, check_revision(true, "b", "a", true), Check.Conflict)
	testing.expect_value(t, check_revision(true, "a", "a", false), Check.Apply)
	testing.expect(t, check_exchange(false, "", false, ""))
	testing.expect(t, !check_exchange(true, "a", false, ""))
	testing.expect(t, !check_exchange(false, "", true, "a"))
	testing.expect(t, !check_exchange(true, "b", true, "a"))
	first := exchange_revision(1)
	testing.expect_value(t, string(first[:]), "0000000000000000000000000000000000000000000000010000000000000000")
	testing.expect(t, commit_allowed(false) && !commit_allowed(true))
}

@(test)
identifiers :: proc(t: ^testing.T) {
	testing.expect(t, valid_id("a.b_c-1", false))
	for bad in ([]string{"", ".a", "a/b", "x-gateway-a", "x-plugin-a"}) {
		testing.expectf(t, !valid_id(bad, false), "admitted %q", bad)
	}
	testing.expect(t, valid_id("x-gateway-a", true))
	testing.expect(t, valid_name("a b", 512))
	for bad in ([]string{"", " a", "a ", "a\u200b", "\u3000a", "a\x00b"}) {
		testing.expectf(t, !valid_name(bad, 512), "admitted %q", bad)
	}
}
