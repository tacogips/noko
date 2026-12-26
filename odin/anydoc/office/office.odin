// Text of Word, Excel, PowerPoint and OpenDocument files, and of Word 97 and PowerPoint 97
// files, from bytes that are already in memory. No file, host or vendor access.
// See docs/migration/noko-office-read.md.
package anydoc_office

import "base:runtime"
import anydoc ".."

// Seeded defects for the negative controls in tests/anydoc/office_check.py. Empty in every
// shipped build.
MUTANT :: #config(OFFICE_MUTANT, "")

@(private)
MAX_ENTRIES :: 10_000
@(private)
MAX_INFLATED :: u64(32_000_000)
@(private)
MAX_STREAM :: u64(32_000_000)
@(private)
MAX_PPT_DEPTH :: 32
@(private)
MAX_COLUMN :: 16_384 // XFD
@(private)
EOCD_WINDOW :: 65_557 // 22 + 65,535
@(private)
OPEN_PASSES :: u64(2)
@(private)
PART_PASSES :: u64(5) // inflate, checksum, UTF-8, two scans

// `input` and `out` are borrowed for the call. Nothing is retained and every allocation is
// released before the return. On failure `length` is 0.
convert :: proc(
	format: anydoc.Format,
	input, out: []u8,
	b: ^anydoc.Budget,
	l: anydoc.Limits,
	allocator: runtime.Allocator,
) -> anydoc.Convert_Result {
	if !anydoc.charge_work(b, l, OPEN_PASSES * u64(len(input))) {return {failure = .Limit}}
	sink := anydoc.Sink {
		buf    = out,
		active = true,
	}
	o := Out {
		sink = &sink, // lifetime: this frame
	}
	f := anydoc.Failure.Malformed
	if starts(input, "PK\x03\x04") {
		f = zip_convert(format, input, &o, b, l, allocator)
	} else if starts(input, "\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1") {
		f = compound_convert(format, input, &o, b, l, allocator)
	}
	if f != .None {return {charged = sink.high, failure = f}}
	return {length = sink.len, charged = sink.high, truncated = sink.omitted}
}

@(private)
zip_convert :: proc(
	format: anydoc.Format,
	input: []u8,
	o: ^Out,
	b: ^anydoc.Budget,
	l: anydoc.Limits,
	allocator: runtime.Allocator,
) -> anydoc.Failure {
	sel: Selector
	flavor: Flavor
	#partial switch format {
	case .Docx:
		sel, flavor = .Document, .Word
	case .Pptx:
		sel, flavor = .Slides, .Slide
	case .Excel:
		sel = .Sheets
	case .Odt, .Ods, .Odp:
		sel, flavor = .Content, .Open_Document
	case:
		return .Malformed
	}
	store, count, f := zip_parts(input, sel, allocator)
	if f != .None {return f}
	defer delete(store, allocator)
	parts := store[:count]
	if sel == .Sheets {return sheets_convert(input, parts, o, b, l, allocator)}
	o.gap = "\n\n"
	for p in parts {
		data, lf := zip_load(input, p, b, l, allocator)
		if lf != .None {return lf}
		out_begin(o)
		tf := xml_text(data, flavor, o)
		out_end(o)
		delete(data, allocator)
		if tf != .None {return tf}
	}
	return .None
}

@(private)
SHARED_STRINGS :: "xl/sharedStrings.xml"

// Shared strings first and kept, then one sheet at a time.
@(private)
sheets_convert :: proc(
	input: []u8,
	parts: []Part,
	o: ^Out,
	b: ^anydoc.Budget,
	l: anydoc.Limits,
	allocator: runtime.Allocator,
) -> anydoc.Failure {
	strings_at := -1
	for p, i in parts {
		if p.name == SHARED_STRINGS {strings_at = i}
	}
	if len(parts) == (1 if strings_at >= 0 else 0) {return .Malformed}
	shared: Shared
	defer delete(shared.part, allocator)
	defer delete(shared.table, allocator)
	defer cache_destroy(&shared.cache, allocator)
	if strings_at >= 0 {
		data, lf := zip_load(input, parts[strings_at], b, l, allocator)
		if lf != .None {return lf}
		shared.part = data
		spans, tf := shared_table(shared.part, allocator)
		if tf != .None {return tf}
		shared.table = spans
		cache, cached := cache_make(len(spans), len(shared.part), allocator)
		if !cached {return .Allocation}
		shared.cache = cache
	}
	rows: u64
	for p, i in parts {
		if i == strings_at {continue}
		data, lf := zip_load(input, p, b, l, allocator)
		if lf != .None {return lf}
		sf := sheet_text(data, &shared, o, &rows, b, l)
		delete(data, allocator)
		if sf != .None {return sf}
	}
	return .None
}

@(private)
compound_convert :: proc(
	format: anydoc.Format,
	input: []u8,
	o: ^Out,
	b: ^anydoc.Budget,
	l: anydoc.Limits,
	allocator: runtime.Allocator,
) -> anydoc.Failure {
	c: Compound
	defer ole_destroy(&c)
	if f := ole_open(&c, input, b, l, allocator); f != .None {return f}
	_, encrypted, ef := ole_find(&c, "EncryptedPackage")
	if ef != .None {return ef}
	if encrypted {return .Encrypted}
	#partial switch format {
	case .Doc:
		return doc_convert(&c, o, b, l)
	case .Ppt:
		return ppt_convert(&c, o, b, l)
	case .Excel:
		for name in ([?]string{"Workbook", "Book"}) {
			_, found, f := ole_find(&c, name)
			if f != .None {return f}
			if found {return .Unsupported}
		}
	}
	return .Malformed
}

// ---- checked reads: the only way an offset or length from a file reaches a slice --------

@(private)
fits :: proc(off, n, total: u64) -> bool {return off <= total && n <= total - off}

@(private)
cut :: proc(b: []u8, off, n: u64) -> (part: []u8, ok: bool) {
	if !fits(off, n, u64(len(b))) {return nil, false}
	return b[int(off):int(off + n)], true
}

@(private)
rd16 :: proc(b: []u8, off: u64) -> (v: u16, ok: bool) {
	p := cut(b, off, 2) or_return
	return u16(p[0]) | u16(p[1]) << 8, true
}

@(private)
rd32 :: proc(b: []u8, off: u64) -> (v: u32, ok: bool) {
	p := cut(b, off, 4) or_return
	return u32(p[0]) | u32(p[1]) << 8 | u32(p[2]) << 16 | u32(p[3]) << 24, true
}

@(private)
starts :: proc(b: []u8, prefix: string) -> bool {
	return len(b) >= len(prefix) && string(b[:len(prefix)]) == prefix
}
