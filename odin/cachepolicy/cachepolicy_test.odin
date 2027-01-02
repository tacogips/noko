#+test
package cachepolicy

import "core:mem"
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

	issued, named := exchange_sequence("0000000000000000000000000000000000000000000001a20000000000000000")
	testing.expect(t, named && issued == 0x1a2)
	for other in ([]string {
		"", // too short
		"8265d0f3c9646c182a5012d7f60ea478b359debcca49a83592a6ca02d26cb8ea",
		"0000000000000000000000000000000000000000000000010000000000000001",
	}) {
		_, found := exchange_sequence(other)
		testing.expectf(t, !found, "named %q", other)
	}
	second := exchange_revision(2)
	testing.expect(t, counter_covers(2, 2, string(second[:])) && counter_covers(0, 0, "a"))
	testing.expect(t, !counter_covers(1, 0, string(second[:])), "an exchange revision ahead")
	testing.expect(t, !counter_covers(2, 3, string(second[:])), "a rank ahead")
	testing.expect(t, !counter_covers(2, -1, string(second[:])), "a negative rank")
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

// The last expiry that can be written, one millisecond later, and offsets that
// carry a four digit local time past it or before the epoch.
@(test)
expiry_stays_four_digit :: proc(t: ^testing.T) {
	last, parsed := parse_rfc3339("9999-12-31T23:59:58.999Z")
	testing.expect(t, parsed)
	testing.expect_value(t, last, i64(253_402_300_798_999))
	expires, fits := expiry_ms(last, 1)
	testing.expect(t, fits)
	testing.expect_value(t, expires, i64(MAXIMUM_TIME_MS))
	testing.expect_value(t, format_ms(expires, context.temp_allocator), "9999-12-31T23:59:59.999Z")
	testing.expect(t, fetched_admissible(last, last, 1))
	_, fits = expiry_ms(last + 1, 1)
	testing.expect(t, !fits)
	testing.expect(t, !fetched_admissible(last + 1, last + 1, 1))
	_, fits = expiry_ms(last, 2)
	testing.expect(t, !fits)
	_, fits = expiry_ms(max(i64), 1)
	testing.expect(t, !fits)
	_, fits = expiry_ms(-1, 1)
	testing.expect(t, !fits)

	ms, ok := parse_rfc3339("9999-12-31T23:59:59.999+00:00")
	testing.expect(t, ok && ms == MAXIMUM_TIME_MS)
	ms, ok = parse_rfc3339("9999-12-31T23:59:59.999-00:01")
	testing.expect(t, ok && ms == MAXIMUM_TIME_MS + 60_000)
	testing.expect(t, !fetched_admissible(ms, ms, 1))
	ms, ok = parse_rfc3339("1970-01-01T00:00:00+00:01")
	testing.expect(t, ok && ms == -60_000)
}

// Equal content has one revision whatever the write, different content another.
@(test)
revision_identity :: proc(t: ^testing.T) {
	first := put_revision("s", "a", 1000, `{"value":0}`, 1)
	again := put_revision("s", "a", 1000, `{"value":0}`, 2)
	testing.expect_value(t, string(again[:]), string(first[:]))
	document := content_revision("s", `{"fetchedAt":"1970-01-01T00:00:01.000Z","key":"a","payload":{"value":0}}`)
	testing.expect_value(t, string(first[:]), string(document[:]))
	for other in ([]Revision {
		put_revision("t", "a", 1000, `{"value":0}`, 1),
		put_revision("s", "b", 1000, `{"value":0}`, 1),
		put_revision("s", "a", 1001, `{"value":0}`, 1),
		put_revision("s", "a", 1000, `{"value":1}`, 1),
	}) {
		changed := other
		testing.expect(t, string(changed[:]) != string(first[:]))
	}
}

// Every release and growth must name the size that was allocated.
@(private = "file")
Sized :: struct {
	inner:            mem.Allocator,
	pointers:         [32]rawptr,
	sizes:            [32]int,
	live, mismatches: int,
	refuse_growth:    bool,
}

@(private = "file")
sized_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Sized)(data)
	if s.refuse_growth && old_memory != nil && (mode == .Resize || mode == .Resize_Non_Zeroed) {
		return nil, .Out_Of_Memory
	}
	slot := -1
	if old_memory != nil {
		for pointer, i in s.pointers {
			if pointer == old_memory {
				slot = i
			}
		}
		if slot < 0 || s.sizes[slot] != old_size {
			s.mismatches += 1
		}
	}
	out, err := s.inner.procedure(s.inner.data, mode, size, alignment, old_memory, old_size, loc)
	if err != nil {
		return out, err
	}
	#partial switch mode {
	case .Free:
		if slot >= 0 {
			s.pointers[slot] = nil
			s.live -= 1
		}
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if slot < 0 {
			for pointer, i in s.pointers {
				if pointer == nil {
					slot = i
					s.live += 1
					break
				}
			}
		}
		if slot >= 0 {
			s.pointers[slot], s.sizes[slot] = raw_data(out), size
		}
	}
	return out, err
}

// The golden vector through put_revision, released exactly as allocated.
@(test)
put_revision_releases_what_it_took :: proc(t: ^testing.T) {
	sized := Sized{inner = context.allocator}
	payload := `{"line":"x\n/y\u0001"}`
	{
		context.allocator = {sized_proc, &sized}
		for _ in 0 ..< 3 {
			got := put_revision("scope", `é/"`, 1_700_000_000_000, payload, 1)
			testing.expect_value(t, string(got[:]), "8265d0f3c9646c182a5012d7f60ea478b359debcca49a83592a6ca02d26cb8ea")
		}
	}
	testing.expect_value(t, sized.mismatches, 0)
	testing.expect_value(t, sized.live, 0)

	// A refused growth is latched, so the caller publishes nothing.
	sized.refuse_growth = true
	latch := Latch{backing = {sized_proc, &sized}}
	{
		context.allocator = latch_allocator(&latch)
		_ = put_revision("scope", "k", 1_700_000_000_000, payload, 1)
	}
	testing.expect(t, latch.failed)
	testing.expect_value(t, sized.mismatches, 0)
	testing.expect_value(t, sized.live, 0)
}
