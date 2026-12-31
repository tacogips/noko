#+test

package decoder

import "core:strings"
import "core:testing"
import companion "../../../odin/companion"

@(test)
truncations_and_suffixes :: proc(t: ^testing.T) {
	for fixture in FIXTURES {
		for n in 0 ..< len(fixture.raw) {
			want := companion.Decode_Status.Framing
			if n > len(MAGIC) + 1 && fixture.raw[n - 1] == '\n' do want = .Missing
			expect_rejection(t, fixture.name, "proper prefix", fixture.raw[:n], want, n)
		}

		last_start := strings.last_index_byte(fixture.raw[:len(fixture.raw) - 1], '\n') + 1
		last_row := fixture.raw[last_start:]
		expect_rejection(t, fixture.name, "omit final row", fixture.raw[:last_start], .Missing)

		buffer: [2048]u8
		n := copy(buffer[:], fixture.raw)
		duplicate_len := copy(buffer[n:], last_row)
		expect_rejection(t, fixture.name, "duplicate final row", string(buffer[:n + duplicate_len]), .Trailing)
		suffixes := [4]string{"junk\n", " \n", "\n\n", "manifest.v1\n"}
		for suffix in suffixes {
			suffix_len := copy(buffer[n:], suffix)
			expect_rejection(t, fixture.name, "LF-terminated suffix", string(buffer[:n + suffix_len]), .Trailing)
		}

		// Check all byte values after the complete sentence. The global
		// encoding and final LF checks still precede trailing data.
		for value in 0 ..< 256 {
			buffer[n] = u8(value)
			want := companion.Decode_Status.Encoding
			if value == 0x0a {
				want = .Trailing
			} else if value >= 0x20 && value <= 0x7e {
				want = .Framing
			}
			expect_rejection(t, fixture.name, "one-byte suffix", string(buffer[:n + 1]), want, value)
		}
	}
}

@(test)
size_and_global_encoding_precedence :: proc(t: ^testing.T) {
	testing.expect(t, companion.MAX_MANIFEST_BYTES == 65536)
	testing.expect(t, companion.MAX_SIGNATURE_BYTES == 128)

	// This is the frozen later-gate size control. The decoder takes one
	// manifest only. Tests for metadata and authentication stay with that gate.
	signature_size_control: [129]u8
	testing.expect(t, len(signature_size_control) > companion.MAX_SIGNATURE_BYTES)

	buffer: [65537]u8
	for &b in buffer do b = 'x'
	expect_rejection(t, "all", "65535 missing LF", string(buffer[:65535]), .Framing)
	expect_rejection(t, "all", "65536 missing LF", string(buffer[:65536]), .Framing)
	expect_rejection(t, "all", "65537 missing LF", string(buffer[:]), .Too_Large)

	buffer[65534] = 0x7f
	expect_rejection(t, "all", "65535 DEL", string(buffer[:65535]), .Encoding)
	expect_rejection(t, "all", "65536 DEL", string(buffer[:65536]), .Encoding)
	expect_rejection(t, "all", "65537 DEL", string(buffer[:]), .Too_Large)
}

@(test)
grammar_boundaries_and_first_error :: proc(t: ^testing.T) {
	edits := [?]Edit{
		{"blank magic", MAGIC, "", .Framing, .Invalid},
		{"leading space on magic", MAGIC, " " + MAGIC, .Framing, .Invalid},
		{"double space on magic", MAGIC, "bad  magic", .Framing, .Invalid},
		{"framed extra magic token", MAGIC, MAGIC + " v1", .Magic, .Invalid},
		{"magic before header framing", MAGIC + "\n", "noko.companions.v2\n\n", .Magic, .Invalid},
		{"BOM before magic", MAGIC, "\xef\xbb\xbf" + MAGIC, .Encoding, .Invalid},
		{"VT before magic", MAGIC, "\x0b" + MAGIC, .Encoding, .Invalid},
		{"header blank before fields", "\n1.2.3 ", "\n\n1.2.3 ", .Framing, .Invalid},
		{"header leading space before fields", "\n1.2.3 ", "\n bad ", .Framing, .Invalid},
		{"header trailing space before fields", " 1\n" + BIN_ROW, " 2 \n" + BIN_ROW, .Framing, .Invalid},
		{"header double space before arity", "\n1.2.3 ", "\n bad  extra ", .Framing, .Invalid},
		{"short header before version", "\n1.2.3 " + COMMIT, "\nbad", .Columns, .Invalid},
		{"long header before version", "\n1.2.3 ", "\nbad extra ", .Columns, .Invalid},
		{"version before commit", "1.2.3 " + COMMIT, "bad bad", .Version, .Invalid},
		{"absent version", "1.2.3 ", "- ", .Version, .Invalid},
		{"version prefix", "1.2.3 ", "v1.2.3 ", .Version, .Invalid},
		{"version suffix", "1.2.3 ", "1.2.3-rc1 ", .Version, .Invalid},
		{"version build suffix", "1.2.3 ", "1.2.3+4 ", .Version, .Invalid},
		{"version component padding", "1.2.3 ", "1.00.3 ", .Version, .Invalid},
		{"version empty component", "1.2.3 ", "1..3 ", .Version, .Invalid},
		{"version wrong delimiter", "1.2.3 ", "1,2,3 ", .Version, .Invalid},
		{"version missing component", "1.2.3 ", "1.2 ", .Version, .Invalid},
		{"version excess component", "1.2.3 ", "1.2.3.0 ", .Version, .Invalid},
		{"version first component ten digits", "1.2.3 ", "1000000000.0.0 ", .Version, .Invalid},
		{"version middle component ten digits", "1.2.3 ", "0.1000000000.0 ", .Version, .Invalid},
		{"version last component ten digits", "1.2.3 ", "0.0.1000000000 ", .Version, .Invalid},
		{"version overall width", "1.2.3 ", "9999999999.9999999999.9999999999 ", .Version, .Invalid},
		{"absent commit", COMMIT, "-", .Commit, .Invalid},
		{"overlong commit", COMMIT, COMMIT + "a", .Commit, .Invalid},
		{"absent target", " darwin-arm64 ", " - ", .Target, .Invalid},
		{"target before floor", " darwin-arm64 14.0 ", " - 14..0 ", .Target, .Invalid},
		{"absent floor", " 14.0 ", " - ", .Floor, .Invalid},
		{"floor prefix", " 14.0 ", " v14.0 ", .Floor, .Invalid},
		{"floor suffix", " 14.0 ", " 14.0beta ", .Floor, .Invalid},
		{"floor wrong delimiter", " 14.0 ", " 14/0 ", .Floor, .Invalid},
		{"floor excess component", " 14.0 ", " 14.0.0 ", .Floor, .Invalid},
		{"floor major ten digits", " 14.0 ", " 1000000000.0 ", .Floor, .Invalid},
		{"floor minor ten digits", " 14.0 ", " 0.1000000000 ", .Floor, .Invalid},
		{"floor overall width", " 14.0 ", " 9999999999.9999999999 ", .Floor, .Invalid},
		{"floor before team", " 14.0 FIXTURE001 ", " 14..0 - ", .Floor, .Invalid},
		{"team short", " FIXTURE001 ", " FIXTURE01 ", .Team, .Invalid},
		{"team long", " FIXTURE001 ", " FIXTURE0001 ", .Team, .Invalid},
		{"team lowercase", " FIXTURE001 ", " fIXTURE001 ", .Team, .Invalid},
		{"team punctuation", " FIXTURE001 ", " FIXTURE-01 ", .Team, .Invalid},
		{"absent protocol", " 1\n" + BIN_ROW, " -\n" + BIN_ROW, .Protocol, .Invalid},
		{"padded protocol", " 1\n" + BIN_ROW, " 01\n" + BIN_ROW, .Protocol, .Invalid},
		{"protocol before member framing", " 1\n" + BIN_ROW, " 2\n\n", .Protocol, .Invalid},
		{"member framing before arity", BIN_ROW, " next  dir\n", .Framing, .Invalid},
		{"member trailing space", BIN_ROW, "bin dir 0700 0 - - - \n", .Framing, .Invalid},
		{"member arity before path", BIN_ROW, "next dir\n", .Columns, .Invalid},
		{"absent path", BIN_ROW, "- dir 0700 0 - - -\n", .Path, .Invalid},
		{"path before kind", BIN_ROW, "next link 0700 0 - - -\n", .Path, .Invalid},
		{"kind case", BIN_ROW, "bin Dir 0700 0 - - -\n", .Kind, .Invalid},
		{"kind before mode", BIN_ROW, "bin - 700 0 - - -\n", .Kind, .Invalid},
		{"mode before length", BIN_ROW, "bin dir - 1 - - -\n", .Mode, .Invalid},
		{"length before digest", BIN_ROW, "bin dir 0700 - bad - -\n", .Length, .Invalid},
		{"digest before signing ID", BIN_ROW, "bin dir 0700 0 bad bad -\n", .Digest, .Invalid},
		{"signing ID before CDHash", BIN_ROW, "bin dir 0700 0 - bad bad\n", .Signing_ID, .Invalid},
		{"positive length sign", " 16 " + STORAGE_DIGEST, " +16 " + STORAGE_DIGEST, .Length, .Invalid},
		{"length separator", " 16 " + STORAGE_DIGEST, " 1_6 " + STORAGE_DIGEST, .Length, .Invalid},
		{"length suffix", " 16 " + STORAGE_DIGEST, " 16b " + STORAGE_DIGEST, .Length, .Invalid},
		{"21-digit length", " 16 " + STORAGE_DIGEST, " 100000000000000000000 " + STORAGE_DIGEST, .Length, .Invalid},
		{"overlong digest", STORAGE_DIGEST, STORAGE_DIGEST + "0", .Digest, .Invalid},
		{"overlong CDHash", STORAGE_CDHASH, STORAGE_CDHASH + "0", .CDHash, .Invalid},
		{"host with storage ID", "com.tacogips.noko ", STORAGE_ID + " ", .Signing_ID, .Invalid},
		{"storage with host ID", STORAGE_ID, "com.tacogips.noko", .Signing_ID, .Invalid},
		{"metadata path", BIN_ROW, "manifest.sig file 0600 0 - - -\n", .Path, .Invalid},
		{"self-digest path", BIN_ROW, "manifest.v1 file 0600 0 - - -\n", .Path, .Invalid},
		{"payload wrapper", BIN_ROW, "payload/bin dir 0700 0 - - -\n", .Path, .Invalid},
		{"installer path", BIN_ROW, "noko-companion-install exe 0755 0 - - -\n", .Path, .Invalid},
		{"root path", BIN_ROW, ". dir 0700 0 - - -\n", .Path, .Invalid},
		{"global encoding after bad magic", MAGIC, "bad\n\x7f", .Encoding, .Invalid},
		{"wire-order error before later framing", BIN_ROW, "next dir 0700 0 - - -\n\n", .Path, .Invalid},
	}
	for fixture in FIXTURES {
		for edit in edits do expect_edit(t, fixture, edit)
		expect_edit(t, fixture, {"absent build", fixture.build, "-", .Build, .Invalid})
		build_start := len(MAGIC) + len("\n1.2.3 ") + len(COMMIT) + 1
		build_target_end := build_start + len(fixture.build) + len(" darwin-arm64")
		expect_edit(t, fixture, {
			"build before target", fixture.raw[build_start:build_target_end],
			"- -", .Build, .Invalid,
		})
		commit_start := len(MAGIC) + len("\n1.2.3 ")
		expect_edit(t, fixture, {
			"commit before build", fixture.raw[commit_start:build_start + len(fixture.build)],
			"- -", .Commit, .Invalid,
		})
		expect_edit(t, fixture, {
			"uppercase build", fixture.build, "A111111111111111111111111111111111111111111111111111111111111111",
			.Build, .Invalid,
		})

		for i in 0 ..< fixture.count {
			row := fixture.rows[i]
			if row.member.kind != .File do continue
			at := strings.index(fixture.raw, row.member.sha256)
			end := at + len(row.member.sha256) + len(" - -\n")
			if !testing.expect(t, at >= 0 && end <= len(fixture.raw)) do continue
			anchor := fixture.raw[at:end]
			field: [128]u8
			n := copy(field[:], row.member.sha256)
			id_end := n + copy(field[n:], " " + STORAGE_ID + " -\n")
			expect_edit(t, fixture, {"file signing ID", anchor, string(field[:id_end]), .Signing_ID, .Invalid})
			hash_end := n + copy(field[n:], " - " + STORAGE_CDHASH + "\n")
			expect_edit(t, fixture, {"file CDHash", anchor, string(field[:hash_end]), .CDHash, .Invalid})
		}

		one_changed, ids_swapped: [2048]u8
		n, ok := replace_once(one_changed[:], fixture.raw, STORAGE_ID, "com.tacogips.noko")
		// Match the unique host digest and CDHash along with its ID so the
		// already-edited storage row cannot become the second edit's anchor.
		host_index := 1 if fixture.selection == .Voice else 8
		host := fixture.rows[host_index].member
		host_at := strings.index(fixture.raw, host.sha256)
		if !testing.expect(t, ok && host_at >= 0) do continue
		host_suffix_len := len(host.sha256) + 1 + len(host.signing_id) + 1 + len(host.cdhash) + 1
		host_suffix := fixture.raw[host_at:host_at + host_suffix_len]
		new_suffix: [160]u8
		new_len := copy(new_suffix[:], host.sha256)
		new_len += copy(new_suffix[new_len:], " " + STORAGE_ID + " ")
		new_len += copy(new_suffix[new_len:], host.cdhash)
		new_suffix[new_len] = '\n'
		swapped_len, swapped_ok := replace_once(ids_swapped[:], string(one_changed[:n]),
		                                       host_suffix, string(new_suffix[:new_len + 1]))
		if testing.expect(t, swapped_ok) {
			expect_rejection(t, fixture.name, "swapped host and storage IDs",
			                 string(ids_swapped[:swapped_len]), .Signing_ID)
		}
	}
}
