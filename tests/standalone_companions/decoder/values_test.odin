#+test

package decoder

import "core:testing"
import companion "../../../odin/companion"

@(test)
syntactically_valid_alternate_values :: proc(t: ^testing.T) {
	// Every alternate starts from frozen input and alters one token. Versions,
	// floors, teams, lengths and digests here carry no observed evidence.
	Value_Field :: enum {Version, Floor, Team, Commit, Build, Length, Digest, CDHash}
	Value_Case :: struct {
		label, before, after: string,
		field: Value_Field,
		length: u64,
	}

	for fixture in FIXTURES {
		cases := [?]Value_Case{
			{"zero version components", "1.2.3 ", "0.0.0 ", .Version, 0},
			{"nine-digit version components", "1.2.3 ", "999999999.123456789.999999999 ", .Version, 0},
			{"zero floor components", " 14.0 ", " 0.0 ", .Floor, 0},
			{"nine-digit floor components", " 14.0 ", " 123456789.999999999 ", .Floor, 0},
			{"alternate mixed team", " FIXTURE001 ", " 01Z9QW2H5K ", .Team, 0},
			{"all-digit team", " FIXTURE001 ", " 0123456789 ", .Team, 0},
			{"all-letter team", " FIXTURE001 ", " ABCDEFGHIJ ", .Team, 0},
			{"alternate commit", COMMIT, "baaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .Commit, 0},
			{"alternate build", fixture.build,
			 "f0123456789abcdef0123456789abcde" + "f0123456789abcdef0123456789abcde", .Build, 0},
			{"zero executable length", " 16 " + STORAGE_DIGEST, " 0 " + STORAGE_DIGEST, .Length, 0},
			{"high-bit executable length", " 16 " + STORAGE_DIGEST, " 9223372036854775808 " + STORAGE_DIGEST, .Length, 9223372036854775808},
			{"maximum executable length", " 16 " + STORAGE_DIGEST, " 18446744073709551615 " + STORAGE_DIGEST, .Length, max(u64)},
			{"alternate member digest", STORAGE_DIGEST, "74fe53547c695e38de8f6f10e8c2f62b99e4f5c248a552efd35a35910eae9302", .Digest, 0},
			{"alternate executable CDHash", STORAGE_CDHASH, "b444444444444444444444444444444444444444", .CDHash, 0},
		}

		// The frozen Apple-only inventory ends after storage. Both has the
		// same Apple prefix followed by the Voice rows.
		storage_index := 2 if fixture.selection == .Voice else 9
		for sample in cases {
			edited, owner: [2048]u8
			n, ok := replace_once(edited[:], fixture.raw, sample.before, sample.after)
			if !testing.expectf(t, ok, "%s/%s: invalid edit anchor or size", fixture.name, sample.label) do continue
			input := string(owner[:copy(owner[:], edited[:n])])
			got, status := decode_without_allocations(input)
			testing.expectf(t, input == string(edited[:n]), "%s/%s: input changed", fixture.name, sample.label)
			if !testing.expectf(t, status == .Decoded, "%s/%s: got %v", fixture.name, sample.label, status) do continue
			testing.expectf(t, got.raw == input && raw_data(got.raw) == raw_data(input) && got.count == fixture.count,
			                "%s/%s: raw span or count differs", fixture.name, sample.label)

			storage := got.members[storage_index]
			matches: bool
			switch sample.field {
			case .Version: matches = got.version == sample.after[:len(sample.after) - 1]
			case .Floor:   matches = got.floor == sample.after[1:len(sample.after) - 1]
			case .Team:    matches = got.team == sample.after[1:len(sample.after) - 1]
			case .Commit:  matches = got.commit == sample.after
			case .Build:   matches = got.build_sha256 == sample.after
			case .Length:  matches = storage.length == sample.length
			case .Digest:  matches = storage.sha256 == sample.after
			case .CDHash:  matches = storage.cdhash == sample.after
			}
			testing.expectf(t, matches, "%s/%s: edited value differs", fixture.name, sample.label)
		}

		// Each selection contains a file. Zero bytes are syntactically
		// permitted for that kind as well as for an executable.
		if fixture.selection == .Voice {
			expect_empty_file(t, fixture, 6, " 65 " + SIDECAR.member.sha256, " 0 " + SIDECAR.member.sha256)
		} else {
			expect_empty_file(t, fixture, 3, " 14 " + PLIST.member.sha256, " 0 " + PLIST.member.sha256)
		}
	}
}

expect_empty_file :: proc(t: ^testing.T, fixture: Fixture, member_index: int, before, after: string) {
	edited, owner: [2048]u8
	n, ok := replace_once(edited[:], fixture.raw, before, after)
	if !testing.expectf(t, ok, "%s/empty file: invalid edit anchor or size", fixture.name) do return
	raw := string(owner[:copy(owner[:], edited[:n])])
	got, status := decode_without_allocations(raw)
	expected := fixture.rows[member_index].member
	expected.length = 0
	testing.expectf(t, status == .Decoded && got.members[member_index] == expected,
	                "%s/empty file: got %v, %v", fixture.name, status, got.members[member_index])
	testing.expectf(t, raw == string(edited[:n]), "%s/empty file: input changed", fixture.name)
}
