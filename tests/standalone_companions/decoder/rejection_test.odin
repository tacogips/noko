#+test

package decoder

import "core:strings"
import "core:testing"
import companion "../../../odin/companion"

// Large enough for the frozen oversize edit, including its untouched suffix.
EDIT_CAPACITY :: 65537 + 2048

expect_rejection :: proc(t: ^testing.T, set_name, label, expected_input: string, want: companion.Decode_Status, variant := -1) {
	owner: [EDIT_CAPACITY]u8
	if !testing.expectf(t, len(expected_input) <= len(owner), "%s/%s: input exceeds harness storage", set_name, label) {
		return
	}
	raw := string(owner[:copy(owner[:], expected_input)])
	got, status := decode_without_allocations(raw)
	// Compare the writable backing buffer against the independent original.
	testing.expectf(t, raw == expected_input, "%s/%s (%d): input changed", set_name, label, variant)
	testing.expectf(t, status == want, "%s/%s (%d): got %v, expected %v", set_name, label, variant, status, want)
	testing.expectf(t, zero_manifest(got), "%s/%s (%d): failure returned a nonzero manifest", set_name, label, variant)
}

Edit :: struct {
	label, before, after: string,
	want: companion.Decode_Status,
	only: companion.Selection, // Invalid means every set. Voice and Apple also apply to Both.
}

// The first 48 edits mirror the frozen oracle names and byte changes.
ORACLE_EDITS :: [48]Edit{
	{"unknown_format", MAGIC, "noko.companions.v2", .Magic, .Invalid},
	{"version", "1.2.3 ", "invalid ", .Version, .Invalid},
	{"commit_width", COMMIT, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .Commit, .Invalid},
	{"commit_case", COMMIT, "Aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .Commit, .Invalid},
	{"build_digest_width", " darwin-arm64", "0 darwin-arm64", .Build, .Invalid},
	{"target", " darwin-arm64 ", " darwin-amd64 ", .Target, .Invalid},
	{"deployment_floor", " 14.0 ", " 014.0 ", .Floor, .Invalid},
	{"team_missing", " FIXTURE001 ", " - ", .Team, .Invalid},
	{"team_non_ascii", " FIXTURE001 ", " FIXTURE00\xff ", .Encoding, .Invalid},
	{"protocol", " 1\n" + BIN_ROW, " 2\n" + BIN_ROW, .Protocol, .Invalid},
	{"path_alias", "bin/noko-storage exe", "bin/./noko-storage exe", .Path, .Invalid},
	{"path_traversal", "bin/noko-storage exe", "bin/../noko-storage exe", .Path, .Invalid},
	{"path_empty_component", "bin/noko-storage exe", "bin//noko-storage exe", .Path, .Invalid},
	{"path_absolute", "bin/noko-storage exe", "/bin/noko-storage exe", .Path, .Invalid},
	{"path_case", "bin/noko-storage exe", "bin/Noko-storage exe", .Path, .Invalid},
	{"path_nul", "bin/noko-storage exe", "bin/noko\x00-storage exe", .Encoding, .Invalid},
	{"kind", "bin/noko-storage exe", "bin/noko-storage link", .Kind, .Invalid},
	{"mode", "bin/noko-storage exe 0755", "bin/noko-storage exe 0775", .Mode, .Invalid},
	{"mode_width", "bin/noko-storage exe 0755", "bin/noko-storage exe 755", .Mode, .Invalid},
	{"mode_non_octal", "bin/noko-storage exe 0755", "bin/noko-storage exe 0785", .Mode, .Invalid},
	{"length_leading_zero", " 16 " + STORAGE_DIGEST, " 016 " + STORAGE_DIGEST, .Length, .Invalid},
	{"length_negative", " 16 " + STORAGE_DIGEST, " -16 " + STORAGE_DIGEST, .Length, .Invalid},
	{"length_overflow", " 16 " + STORAGE_DIGEST, " 18446744073709551616 " + STORAGE_DIGEST, .Length, .Invalid},
	{"directory_length", BIN_ROW, "bin dir 0700 1 - - -\n", .Length, .Invalid},
	{"directory_digest", BIN_ROW, "bin dir 0700 0 " + STORAGE_DIGEST + " - -\n", .Digest, .Invalid},
	{"digest_missing", STORAGE_DIGEST, "-", .Digest, .Invalid},
	{"digest_width", STORAGE_DIGEST, "64fe53547c695e38de8f6f10e8c2f62b99e4f5c248a552efd35a35910eae930", .Digest, .Invalid},
	{"digest_case", STORAGE_DIGEST, "64FE53547c695e38de8f6f10e8c2f62b99e4f5c248a552efd35a35910eae9302", .Digest, .Invalid},
	{"signing_id_missing", STORAGE_ID, "-", .Signing_ID, .Invalid},
	{"signing_id_token", STORAGE_ID, "com.tacogips/noko.storage", .Signing_ID, .Invalid},
	{"signing_id_long", STORAGE_ID, "", .Signing_ID, .Invalid}, // Filled with 1024 x bytes below.
	{"cdhash_missing", STORAGE_CDHASH, "-", .CDHash, .Invalid},
	{"cdhash_width", STORAGE_CDHASH, "444444444444444444444444444444444444444", .CDHash, .Invalid},
	{"cdhash_case", STORAGE_CDHASH, "A444444444444444444444444444444444444444", .CDHash, .Invalid},
	{"nonexec_signing_id", BIN_ROW, "bin dir 0700 0 - " + STORAGE_ID + " -\n", .Signing_ID, .Invalid},
	{"nonexec_cdhash", BIN_ROW, "bin dir 0700 0 - - " + STORAGE_CDHASH + "\n", .CDHash, .Invalid},
	{"missing_member", BIN_ROW, "", .Path, .Invalid},
	{"duplicate_member", BIN_ROW, BIN_ROW + BIN_ROW, .Path, .Invalid},
	{"extra_member", BIN_ROW, "backup dir 0700 0 - - -\n" + BIN_ROW, .Path, .Invalid},
	{"blank_line", BIN_ROW, BIN_ROW + "\n", .Framing, .Invalid},
	{"crlf", BIN_ROW, "bin dir 0700 0 - - -\r\n", .Encoding, .Invalid},
	{"double_space", BIN_ROW, "bin  dir 0700 0 - - -\n", .Framing, .Invalid},
	{"tab", BIN_ROW, "bin\tdir 0700 0 - - -\n", .Encoding, .Invalid},
	{"missing_column", BIN_ROW, "bin dir 0700 0 - -\n", .Columns, .Invalid},
	{"extra_column", BIN_ROW, "bin dir 0700 0 - - - -\n", .Columns, .Invalid},
	{"manifest_too_large", "1.2.3 ", "", .Too_Large, .Invalid}, // Filled with 65537 x bytes and a space.
	{"voice_sidecar_mode", ".sha256 file 0600 ", ".sha256 file 0644 ", .Mode, .Voice},
	{"apple_resource_mode", "CodeResources file 0644 ", "CodeResources file 0600 ", .Mode, .Apple},
}

// Replacements are scoped to one unique anchor. The returned size addresses
// dst, which remains owned by the caller.
replace_once :: proc(dst: []u8, raw, before, after: string) -> (int, bool) {
	if len(before) == 0 do return 0, false
	at := strings.index(raw, before)
	if at < 0 do return 0, false
	if strings.index(raw[at + 1:], before) >= 0 do return 0, false
	tail := raw[at + len(before):]
	if len(raw) - len(before) + len(after) > len(dst) do return 0, false
	n := copy(dst, raw[:at])
	n += copy(dst[n:], after)
	n += copy(dst[n:], tail)
	return n, true
}

expect_edit :: proc(t: ^testing.T, fixture: Fixture, edit: Edit) {
	edited: [EDIT_CAPACITY]u8
	n, ok := replace_once(edited[:], fixture.raw, edit.before, edit.after)
	if testing.expectf(t, ok, "%s/%s: invalid edit anchor or size", fixture.name, edit.label) {
		expect_rejection(t, fixture.name, edit.label, string(edited[:n]), edit.want)
	}
}

@(test)
frozen_oracle_rejections :: proc(t: ^testing.T) {
	repeated: [65538]u8
	for &b in repeated do b = 'x'
	repeated[len(repeated) - 1] = ' '
	set_anchors := [3]string{" voice 1\n", " apple 1\n", " both 1\n"}
	fixtures := FIXTURES
	apple, both := fixtures[1], fixtures[2]
	// Compare independent literal path rows. The host metadata may differ.
	testing.expect(t, apple.count == 10 && both.count == 14)
	for i in 0 ..< 10 {
		testing.expectf(t, apple.rows[i].member.path == both.rows[i].member.path,
		                "apple/both: member path differs at row %d", i + 1)
	}
	testing.expect(t, both.rows[10].member.path == "libexec")
	for fixture, i in fixtures {
		for original in ORACLE_EDITS {
			if original.only != .Invalid && fixture.selection != .Both && fixture.selection != original.only {
				continue
			}
			edit := original
			switch edit.label {
			case "signing_id_long": edit.after = string(repeated[:1024])
			case "manifest_too_large": edit.after = string(repeated[:])
			}
			expect_edit(t, fixture, edit)
		}

		set_anchor := set_anchors[i]
		expect_edit(t, fixture, {"set_unknown", set_anchor, " neither 1\n", .Set, .Invalid})
		expect_edit(t, fixture, {"set before protocol", set_anchor, " - 0\n", .Set, .Invalid})
		other_set := " both 1\n" if fixture.selection != .Both else " voice 1\n"
		// Apple to Both exhausts the member prefix before libexec.
		want: companion.Decode_Status = .Missing if fixture.selection == .Apple else .Path
		expect_edit(t, fixture, {"set_membership_mismatch", set_anchor, other_set, want, .Invalid})

		bin_start := strings.index(fixture.raw, BIN_ROW)
		if !testing.expect(t, bin_start >= 0) do continue
		second_start := bin_start + len(BIN_ROW)
		row_end := strings.index_byte(fixture.raw[second_start:], '\n')
		if !testing.expect(t, row_end >= 0) do continue
		rows_end := second_start + row_end + 1
		swapped: [2048]u8
		n := copy(swapped[:], fixture.raw[second_start:rows_end])
		n += copy(swapped[n:], BIN_ROW)
		expect_edit(t, fixture, {
			"unsorted_members", fixture.raw[bin_start:rows_end], string(swapped[:n]), .Path, .Invalid,
		})
		expect_rejection(t, fixture.name, "missing_final_lf", fixture.raw[:len(fixture.raw) - 1], .Framing)
	}
}
