#+test
package pdfwrite

// Fixtures with offsets computed here, and a scanner that reads an output's
// xref table and object text without the package reader.

import "core:fmt"
import "core:strings"
import "core:testing"

Fixture_Options :: struct {
	root:      string, // the trailer /Root entry
	extra:     string, // more trailer entries
	skew:      int, // object whose xref offset is wrong by two, 0 for none
	self_prev: bool, // /Prev names this very table
}

DEFAULTS :: Fixture_Options{root = "/Root 1 0 R"}

// Objects are numbered from 1; an empty body is a free entry. The result is in
// the temporary allocator.
build_pdf :: proc(objects: []string, options := DEFAULTS) -> []u8 {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "%PDF-1.7\n")
	offsets := make([]int, len(objects), context.temp_allocator)
	for body, i in objects {
		if body == "" {
			continue
		}
		offsets[i] = strings.builder_len(b)
		fmt.sbprintf(&b, "%d 0 obj\n%s\nendobj\n", i + 1, body)
	}
	xref := strings.builder_len(b)
	fmt.sbprintf(&b, "xref\n0 %d\n0000000000 65535 f \n", len(objects) + 1)
	for body, i in objects {
		if body == "" {
			strings.write_string(&b, "0000000000 00000 f \n")
			continue
		}
		offset := offsets[i] + (2 if options.skew == i + 1 else 0)
		fmt.sbprintf(&b, "%010d 00000 n \n", offset)
	}
	fmt.sbprintf(&b, "trailer\n<< /Size %d %s %s", len(objects) + 1, options.root, options.extra)
	if options.self_prev {
		fmt.sbprintf(&b, " /Prev %d", xref)
	}
	fmt.sbprintf(&b, " >>\nstartxref\n%d\n%%%%EOF\n", xref)
	return b.buf[:]
}

stream_object :: proc(data: string, extra := "") -> string {
	return fmt.tprintf("<< %s/Length %d >>\nstream\n%s\nendstream", extra, len(data), data)
}

CATALOG :: "<< /Type /Catalog /Pages 2 0 R >>"

// One page showing `content`.
one_page :: proc(content: string) -> []u8 {
	return build_pdf(
		{
			CATALOG,
			"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
			"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 10 10] /Contents 4 0 R >>",
			stream_object(content),
		},
	)
}

counter_fill :: proc(ctx: rawptr, dst: []u8) {
	next := (^u8)(ctx)
	for &b in dst {
		next^ += 1
		b = next^
	}
}

// Sources, budget and emitter of one command. It must not be moved.
Session :: struct {
	sources: []Source,
	budget:  Budget,
	emitter: Emitter,
	seed:    u8,
}

session_open :: proc(s: ^Session, inputs: [][]u8, password := "", use_password := false) -> Failure {
	s.sources = make([]Source, len(inputs))
	for input, i in inputs {
		if f := source_open(&s.sources[i], input, use_password, transmute([]u8)password, &s.budget, context.allocator); f != nil {
			return f
		}
	}
	return emitter_init(&s.emitter, s.sources, Rng{ctx = &s.seed, fill = counter_fill}, &s.budget, context.allocator)
}

session_close :: proc(s: ^Session) {
	emitter_destroy(&s.emitter)
	for &source in s.sources {
		source_close(&source)
	}
	delete(s.sources)
}

// Picks every page of every source.
every_page :: proc(s: ^Session) -> []Pick {
	picks := make([dynamic]Pick, context.temp_allocator)
	for &source, i in s.sources {
		for page in 0 ..< source_pages(&source) {
			append(&picks, Pick{source = u32(i), page = u32(page)})
		}
	}
	return picks[:]
}

picks_of :: proc(pages: ..u32) -> []Pick {
	picks := make([]Pick, len(pages), context.temp_allocator)
	for page, i in pages {
		picks[i] = Pick{page = page}
	}
	return picks
}

// The offsets of the xref table of a written file; index 0 is unused.
scan_offsets :: proc(data: []u8) -> (offsets: []int, ok: bool) {
	text := string(data)
	at := strings.last_index(text, "startxref\n")
	if at < 0 {
		return nil, false
	}
	xref := 0
	for c in text[at + 10:] {
		if c < '0' || c > '9' {
			break
		}
		xref = xref * 10 + int(c - '0')
	}
	if xref >= len(text) || !strings.has_prefix(text[xref:], "xref\n0 ") {
		return nil, false
	}
	pos := xref + 7
	count := 0
	for pos < len(text) && text[pos] >= '0' && text[pos] <= '9' {
		count = count * 10 + int(text[pos] - '0')
		pos += 1
	}
	pos += 1
	if count < 1 || pos + 20 * count > len(text) {
		return nil, false
	}
	out := make([]int, count, context.temp_allocator)
	for i in 1 ..< count {
		for c in text[pos + 20 * i:pos + 20 * i + 10] {
			out[i] = out[i] * 10 + int(c - '0')
		}
	}
	return out, true
}

// The body of object `num`, "" when the table does not point at it.
object_text :: proc(data: []u8, num: int) -> string {
	offsets, ok := scan_offsets(data)
	if !ok || num < 1 || num >= len(offsets) || offsets[num] >= len(data) {
		return ""
	}
	text := string(data[offsets[num]:])
	head := fmt.tprintf("%d 0 obj\n", num)
	if !strings.has_prefix(text, head) {
		return ""
	}
	end := strings.index(text, "\nendobj\n")
	if end < 0 {
		return ""
	}
	return text[len(head):end]
}

has :: proc(data: []u8, needle: string) -> bool {
	return strings.contains(string(data), needle)
}

expect_fault :: proc(t: ^testing.T, f: Failure, status: Status, code: string, loc := #caller_location) {
	testing.expect_value(t, status_of(f), status, loc = loc)
	testing.expect_value(t, code_of(f), code, loc = loc)
}
