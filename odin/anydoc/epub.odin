package anydoc

// Pure EPUB rules shared by Detect and Convert: the dispatch predicate, the canonical
// first-member marker and the admission prices. No parser lives here; the local adapter
// owns the one reader. Prices are conservative admission units, not measured work.

EPUB_MARKER_BYTES :: 58 // 30 byte local header + "mimetype" + "application/epub+zip"
EPUB_MIME :: "application/epub+zip"
EPUB_MIME_NAME :: "mimetype"
EPUB_SCALE :: u64(32) // preflight inflation scale K
EPUB_OPEN_CONTROL_CAP :: u64(48 << 20) // three control members of 16 MiB at most
EPUB_IMPORT_CAP :: u64(128 << 20) // the reader's summed spine limit
EPUB_OCCURRENCE_UNITS :: u64(4_096) // per spine occurrence, repeats included
EPUB_MAX_OCCURRENCES :: u64(1_024)
EPUB_HEAP_CEILING :: u64(384 << 20) // live reader heap per item

// Local header field offsets (little endian).
@(private)
EPUB_FLAGS_AT :: 6
@(private)
EPUB_METHOD_AT :: 8
@(private)
EPUB_COMPRESSED_AT :: 18
@(private)
EPUB_INFLATED_AT :: 22
@(private)
EPUB_NAME_LEN_AT :: 26
@(private)
EPUB_EXTRA_LEN_AT :: 28
@(private)
EPUB_NAME_AT :: 30
@(private)
EPUB_DATA_AT :: EPUB_NAME_AT + len(EPUB_MIME_NAME)
@(private)
EPUB_UTF8_FLAG :: u16(0x0800)

// An ASCII case-insensitive final ".epub" suffix on a name longer than the suffix.
epub_name :: proc(name: string) -> bool {
	suffix := string(".epub")
	if len(name) <= len(suffix) {return false}
	tail := name[len(name) - len(suffix):]
	for i in 0 ..< len(suffix) {
		c := tail[i]
		if c >= 'A' && c <= 'Z' {c += 32}
		if c != suffix[i] {return false}
	}
	return true
}

// Leading `PK 03 04` over a complete head, plus the suffix. Same predicate for both
// operations; a shorter head never selects.
epub_candidate :: proc(name: string, head: []u8) -> bool {
	return len(head) >= DETECT_HEAD_BYTES && has_prefix(head, "PK\x03\x04") && epub_name(name)
}

// Bytes Detect and Convert examine for the marker.
epub_early_bytes :: proc(size: u64) -> u64 {return min(size, u64(EPUB_MARKER_BYTES))}

@(private)
le16 :: proc(b: []u8, at: int) -> u16 {return u16(b[at]) | u16(b[at + 1]) << 8}

@(private)
le32 :: proc(b: []u8, at: int) -> u32 {return u32(le16(b, at)) | u32(le16(b, at + 2)) << 16}

// The exact first member: stored `mimetype` of `application/epub+zip` with no extra
// field, no encryption, no data descriptor and no flag other than UTF-8 names.
epub_marker_ok :: proc(b: []u8) -> bool {
	if len(b) != EPUB_MARKER_BYTES || !has_prefix(b, "PK\x03\x04") {return false}
	mime := u32(len(EPUB_MIME))
	if le16(b, EPUB_FLAGS_AT) & ~EPUB_UTF8_FLAG != 0 {return false}
	if le16(b, EPUB_METHOD_AT) != 0 {return false}
	if le32(b, EPUB_COMPRESSED_AT) != mime || le32(b, EPUB_INFLATED_AT) != mime {return false}
	if int(le16(b, EPUB_NAME_LEN_AT)) != len(EPUB_MIME_NAME) || le16(b, EPUB_EXTRA_LEN_AT) != 0 {return false}
	return string(b[EPUB_NAME_AT:EPUB_DATA_AT]) == EPUB_MIME_NAME && string(b[EPUB_DATA_AT:]) == EPUB_MIME
}

// Open: 4S for snapshot, digest and directory walk, plus the scaled control members.
epub_open_price :: proc(size: u64) -> u64 {
	return 4 * size + min(EPUB_OPEN_CONTROL_CAP, EPUB_SCALE * size)
}

// Import: scaled by compressed size, plus a fixed price per spine occurrence.
epub_import_price :: proc(size, occurrences: u64) -> u64 {
	return min(EPUB_IMPORT_CAP, EPUB_SCALE * size + EPUB_OCCURRENCE_UNITS * occurrences)
}
