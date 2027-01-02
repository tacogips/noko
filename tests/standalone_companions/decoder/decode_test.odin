#+test

package decoder

import "core:mem"
import "core:testing"
import companion "../../../odin/companion"

decode_without_allocations :: proc(raw: string) -> (companion.Manifest, companion.Decode_Status) {
	context.allocator = mem.panic_allocator()
	context.temp_allocator = mem.panic_allocator()
	return decode(raw)
}

zero_member :: proc(member: companion.Member) -> bool {
	return member == companion.Member{} &&
	       raw_data(member.path) == nil && raw_data(member.sha256) == nil &&
	       raw_data(member.signing_id) == nil && raw_data(member.cdhash) == nil
}

zero_manifest :: proc(manifest: companion.Manifest) -> bool {
	if manifest != (companion.Manifest{}) do return false
	fields := [7]string{
		manifest.raw, manifest.version, manifest.commit, manifest.build_sha256,
		manifest.target, manifest.floor, manifest.team,
	}
	for field in fields {
		if raw_data(field) != nil do return false
	}
	for member in manifest.members {
		if !zero_member(member) do return false
	}
	return true
}

expect_span :: proc(t: ^testing.T, raw: string, offset: int, got, want, label: string) {
	if !testing.expectf(t, offset + len(want) <= len(raw), "%s: invalid fixture offset %d", label, offset) {
		return
	}
	span := raw[offset:offset + len(want)]
	testing.expectf(t, got == want && span == want && raw_data(got) == raw_data(span),
	                "%s: expected borrowed %q at byte %d, got %q", label, want, offset, got)
}

expect_manifest :: proc(t: ^testing.T, fixture: Fixture, raw: string, got: companion.Manifest) {
	testing.expectf(t, got.raw == fixture.raw && raw_data(got.raw) == raw_data(raw) && len(got.raw) == len(raw),
	                "%s: full borrowed raw span", fixture.name)
	testing.expectf(t, got.selection == fixture.selection && got.count == fixture.count && got.protocol == 1,
	                "%s: selection, count or protocol mismatch", fixture.name)

	cursor := len(MAGIC) + 1
	header := [6]string{got.version, got.commit, got.build_sha256, got.target, got.floor, got.team}
	expected_header := [6]string{"1.2.3", COMMIT, fixture.build, "darwin-arm64", "14.0", "FIXTURE001"}
	for want, i in expected_header {
		expect_span(t, raw, cursor, header[i], want, fixture.name)
		cursor += len(want) + 1
	}
	cursor += len(fixture.name) + len(" 1\n")
	for i in 0 ..< fixture.count {
		row := fixture.rows[i]
		member := got.members[i]
		want := row.member
		testing.expectf(t, member == want, "%s: member %d (%s) differs: %v", fixture.name, i, want.path, member)
		expect_span(t, raw, cursor, member.path, want.path, want.path)
		kind_width := 3
		if want.kind == .File do kind_width = 4
		cursor += len(want.path) + 1 + kind_width + 1 + len("0755 ") + len(row.wire_length) + 1
		expect_span(t, raw, cursor, member.sha256, want.sha256, want.path)
		cursor += len(want.sha256) + 1
		expect_span(t, raw, cursor, member.signing_id, want.signing_id, want.path)
		cursor += len(want.signing_id) + 1
		expect_span(t, raw, cursor, member.cdhash, want.cdhash, want.path)
		cursor += len(want.cdhash) + 1
	}
	testing.expectf(t, cursor == len(raw), "%s: fixture did not account for all bytes", fixture.name)
	for i in fixture.count ..< len(got.members) {
		testing.expectf(t, zero_member(got.members[i]), "%s: tail member %d is not zero", fixture.name, i)
	}
}

@(test)
frozen_manifests_decode_all_fields :: proc(t: ^testing.T) {
	for fixture in FIXTURES {
		got, status := decode_without_allocations(fixture.raw)
		if testing.expectf(t, status == .Decoded, "%s: got %v", fixture.name, status) {
			expect_manifest(t, fixture, fixture.raw, got)
		}
	}
}

@(test)
borrowed_views_survive_interleaved_calls :: proc(t: ^testing.T) {
	fixtures := FIXTURES
	for fixture, i in fixtures {
		other := fixtures[(i + 1) % len(fixtures)]
		first_owner, second_owner, equal_owner: [2048]u8
		first := string(first_owner[:copy(first_owner[:], fixture.raw)])
		second := string(second_owner[:copy(second_owner[:], other.raw)])
		equal := string(equal_owner[:copy(equal_owner[:], fixture.raw)])

		first_view, first_status := decode_without_allocations(first)
		expect_rejection(t, fixture.name, "interleaved failure", second[:len(second) - 1], .Framing)
		second_view, second_status := decode_without_allocations(second)
		equal_view, equal_status := decode_without_allocations(equal)
		if !testing.expectf(t, first_status == .Decoded && second_status == .Decoded && equal_status == .Decoded,
		                    "%s: success/failure/success sequence: %v/%v/%v",
		                    fixture.name, first_status, second_status, equal_status) {
			continue
		}

		// All three owners remain live and unchanged through these last uses.
		expect_manifest(t, fixture, first, first_view)
		expect_manifest(t, other, second, second_view)
		expect_manifest(t, fixture, equal, equal_view)
		testing.expectf(t, first_view == equal_view && raw_data(first_view.raw) != raw_data(equal_view.raw),
		                "%s: equal bytes at distinct addresses", fixture.name)
	}
}
