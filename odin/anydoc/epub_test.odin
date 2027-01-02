#+test
package anydoc

import "core:testing"

@(private = "file")
head_of :: proc(s: string) -> []u8 {return transmute([]u8)s}

// The canonical first member, written byte by byte from the design, not from the code.
@(private = "file")
canonical_marker :: proc() -> [EPUB_MARKER_BYTES]u8 {
	m: [EPUB_MARKER_BYTES]u8
	copy(m[0:4], "PK\x03\x04")
	m[4] = 20 // version needed
	m[18], m[22] = 20, 20 // compressed and inflated size
	m[26] = 8 // name length
	copy(m[30:38], "mimetype")
	copy(m[38:58], "application/epub+zip")
	return m
}

@(test)
epub_name_suffix :: proc(t: ^testing.T) {
	for name in ([?]string{"a.epub", "A.EPUB", "x.y.EpUb", "春.epub", ".epub1.epub"}) {
		testing.expectf(t, epub_name(name), "%q", name)
	}
	for name in ([?]string{"epub", ".epub", "a.epub ", "a.epubx", "a.zip", "a.txt", "aepub", ""}) {
		testing.expectf(t, !epub_name(name), "%q", name)
	}
}

@(test)
epub_candidate_needs_signature_and_suffix :: proc(t: ^testing.T) {
	head := head_of("PK\x03\x04\x00\x00\x00\x00")
	testing.expect(t, epub_candidate("book.epub", head))
	testing.expect(t, epub_candidate("BOOK.EPUB", head))
	testing.expect(t, !epub_candidate("book.txt", head)) // a renamed book stays Unsupported
	testing.expect(t, !epub_candidate("book.zip", head))
	testing.expect(t, !epub_candidate("book.epub", head_of("hello, not a zip")))
	testing.expect(t, !epub_candidate("book.epub", head_of("PK\x03\x04"))) // incomplete head
	testing.expect(t, !epub_candidate("book.epub", head_of("PK\x05\x06\x00\x00\x00\x00")))
	// Pure detection keeps refusing every ZIP, books included, and conversion has no EPUB path.
	f, fail := detect("book.epub", head)
	testing.expect_value(t, f, Format.Unknown)
	testing.expect_value(t, fail, Failure.Unsupported)
	testing.expect(t, !magic_matches(.Epub, head))
	out: [16]u8
	b: Budget
	r := convert_textual(.Epub, head, out[:], &b, DEFAULT_LIMITS)
	testing.expect_value(t, r.failure, Failure.Unsupported)
	testing.expect_value(t, b, Budget{})
}

@(test)
epub_marker_is_exact :: proc(t: ^testing.T) {
	good := canonical_marker()
	testing.expect(t, epub_marker_ok(good[:]))
	testing.expect_value(t, epub_early_bytes(7), u64(7))
	testing.expect_value(t, epub_early_bytes(58), u64(58))
	testing.expect_value(t, epub_early_bytes(1 << 30), u64(58))
	utf8_flag := canonical_marker()
	utf8_flag[7] = 0x08 // general flag bit 11 alone
	testing.expect(t, epub_marker_ok(utf8_flag[:]))
	testing.expect(t, !epub_marker_ok(good[:57]))
	longer: [EPUB_MARKER_BYTES + 1]u8
	copy(longer[:], good[:])
	testing.expect(t, !epub_marker_ok(longer[:]))

	Mutation :: struct {
		at:   int,
		to:   u8,
		what: string,
	}
	cases := [?]Mutation {
		{0, 'X', "signature"},
		{6, 0x01, "encryption bit"},
		{6, 0x08, "data descriptor bit"},
		{6, 0x02, "other flag bit"},
		{7, 0x18, "utf8 plus another bit"},
		{8, 8, "deflated"},
		{18, 21, "compressed size"},
		{19, 1, "compressed size high byte"},
		{22, 19, "inflated size"},
		{26, 9, "name length"},
		{28, 1, "extra length"},
		{30, 'M', "member name"},
		{37, 'f', "member name tail"},
		{38, 'A', "mime"},
		{57, 'P', "mime tail"},
	}
	for c in cases {
		m := canonical_marker()
		m[c.at] = c.to
		testing.expectf(t, !epub_marker_ok(m[:]), "mutation accepted: %s", c.what)
	}
}

@(test)
epub_prices_do_not_wrap_and_ten_small_books_fit :: proc(t: ^testing.T) {
	ceiling := CEILING_LIMITS.input_bytes
	testing.expect_value(t, epub_open_price(ceiling), 4 * ceiling + EPUB_OPEN_CONTROL_CAP)
	testing.expect_value(t, epub_import_price(ceiling, EPUB_MAX_OCCURRENCES), EPUB_IMPORT_CAP)
	pages := u64(500_000)
	book := u64(EPUB_MARKER_BYTES) + epub_open_price(1_000_000) + epub_import_price(1_000_000, 1_024) + pages + pages + 2 * 1_024
	testing.expect(t, 10 * book <= DEFAULT_LIMITS.work, "ten small books must fit one default batch")
	large := epub_open_price(4_000_000) + epub_import_price(4_000_000, 1_024)
	testing.expect(t, large > 150_000_000, "a four million byte book is priced out of a ten book batch")
}
