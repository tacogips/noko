#+build darwin
// EPUB for the local adapter, through the pinned odin-epub. In-memory only: the reader
// receives the bytes this package already read and checked, never a path. One book is
// opened per item, imported once, and every allocation the reader makes goes through a
// bounded allocator that is a plain value with its ceiling as an argument.
package anydoc_local

import "base:runtime"
import "core:unicode/utf8"
import epub "../../../vendor/odin-epub"
import anydoc ".."

@(private)
EPUB_BOOK_NAME :: "book.epub" // diagnostic name only; never a host path

// ---- bounded allocator ----------------------------------------------------------------

// Every block carries [pad][size] words right before the user pointer so a free that
// reports no size is still accounted. The ceiling covers live user bytes, and a resize
// needs room for the old and the new block at once.
@(private)
BLOCK_MIN_PAD :: 16
@(private)
BLOCK_WORD :: 8

Bounded :: struct {
	parent:  runtime.Allocator,
	ceiling: u64,
	live:    u64,
	refused: bool, // a request was refused for exceeding the ceiling
}

bounded_make :: proc(parent: runtime.Allocator, ceiling: u64) -> Bounded {
	return Bounded{parent = parent, ceiling = ceiling}
}

bounded_allocator :: proc(h: ^Bounded) -> runtime.Allocator {
	return runtime.Allocator{procedure = bounded_proc, data = h}
}

@(private)
block_word :: proc(user: rawptr, back: int) -> ^u64 {return (^u64)(uintptr(user) - uintptr(back))}

@(private)
bounded_fits :: proc(h: ^Bounded, size: int) -> bool {
	return h.live <= h.ceiling && u64(size) <= h.ceiling - h.live
}

@(private)
bounded_alloc :: proc(h: ^Bounded, size, alignment: int, zero: bool, loc: runtime.Source_Code_Location) -> ([]byte, runtime.Allocator_Error) {
	if size < 0 {return nil, .Invalid_Argument}
	if size == 0 {return nil, nil}
	if !bounded_fits(h, size) {
		h.refused = true
		return nil, .Out_Of_Memory
	}
	pad := max(BLOCK_MIN_PAD, alignment)
	mode: runtime.Allocator_Mode = .Alloc
	if !zero {mode = .Alloc_Non_Zeroed}
	raw, err := h.parent.procedure(h.parent.data, mode, pad + size, pad, nil, 0, loc)
	if err != nil {return nil, err}
	user := rawptr(uintptr(raw_data(raw)) + uintptr(pad))
	block_word(user, 2 * BLOCK_WORD)^ = u64(pad)
	block_word(user, BLOCK_WORD)^ = u64(size)
	h.live += u64(size)
	return ([^]byte)(user)[:size], nil
}

@(private)
bounded_free :: proc(h: ^Bounded, user: rawptr, loc := #caller_location) {
	if user == nil {return}
	pad := block_word(user, 2 * BLOCK_WORD)^
	size := block_word(user, BLOCK_WORD)^
	h.live -= min(h.live, size)
	_, _ = h.parent.procedure(h.parent.data, .Free, 0, 0, rawptr(uintptr(user) - uintptr(pad)), 0, loc)
}

// Old storage stays intact and counted when the new block is refused.
@(private)
bounded_resize :: proc(h: ^Bounded, old: rawptr, size, alignment: int, zero: bool, loc: runtime.Source_Code_Location) -> ([]byte, runtime.Allocator_Error) {
	if old == nil {return bounded_alloc(h, size, alignment, zero, loc)}
	if size == 0 {
		bounded_free(h, old)
		return nil, nil
	}
	old_size := int(block_word(old, BLOCK_WORD)^)
	fresh, err := bounded_alloc(h, size, alignment, false, loc)
	if err != nil {return nil, err}
	keep := min(old_size, size)
	copy(fresh[:keep], ([^]byte)(old)[:keep])
	if zero {
		for i in keep ..< size {fresh[i] = 0}
	}
	bounded_free(h, old)
	return fresh, nil
}

@(private)
bounded_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	h := (^Bounded)(data)
	switch mode {
	case .Alloc:
		return bounded_alloc(h, size, alignment, true, loc)
	case .Alloc_Non_Zeroed:
		return bounded_alloc(h, size, alignment, false, loc)
	case .Free:
		bounded_free(h, old_memory)
		return nil, nil
	case .Resize:
		return bounded_resize(h, old_memory, size, alignment, true, loc)
	case .Resize_Non_Zeroed:
		return bounded_resize(h, old_memory, size, alignment, false, loc)
	case .Query_Features:
		set := (^runtime.Allocator_Mode_Set)(old_memory)
		if set != nil {set^ = {.Alloc, .Alloc_Non_Zeroed, .Free, .Resize, .Resize_Non_Zeroed, .Query_Features}}
		return nil, nil
	case .Free_All, .Query_Info:
		return nil, .Mode_Not_Implemented
	}
	return nil, .Mode_Not_Implemented
}

// ---- input and dispatch -----------------------------------------------------------------

// Reserve, read, probe and recheck one admitted descriptor. `have` is a prefix already read
// and charged: only the rest is reserved and read, and the buffer is the whole file. Every
// read attempt and the EOF probe are charged, retries included. The caller frees `input`
// even on failure. Growth, shrink, swap or a permission change since the open fails as Io.
@(private)
load_input :: proc(c: ^Run, index: int, fd: i32, opened: Meta, admit: anydoc.Budget, have: []u8) -> (input: []u8, f: anydoc.Failure) {
	l := c.req.limits
	b := &c.batch.budget
	size := u64(opened.size)
	rest := size - u64(len(have))
	if !anydoc.charge_input(b, l, rest) {return nil, .Limit}
	whole, merr := make([]u8, int(size), c.allocator)
	if merr != nil {return nil, .Allocation}
	input = whole
	copy(input, have)
	got, rf := read_exact(fd, input[len(have):], b, l)
	if rf != .None {return input, rf}
	if u64(got) != rest {return input, .Io}
	fire(.After_Read, index)
	probe_byte: [1]u8
	extra, ef := read_some(fd, probe_byte[:], b, l)
	if ef != .None {return input, ef}
	if extra != 0 {return input, .Io}
	last, lok := fd_meta(fd)
	if !lok {return input, .Io}
	if v := anydoc.admit_read(facts_of(last, c.euid, c.dir_device), l, admit); v != .Ok {
		return input, anydoc.verdict_failure(v)
	}
	if last.device != opened.device || last.inode != opened.inode || last.size != opened.size {return input, .Io}
	return input, .None
}

// Detect for a `PK 03 04` head with the book suffix: extend the head read on the same
// descriptor to the canonical marker, and only a matching marker reserves the whole file.
// `head` is the marker-sized stack buffer whose first `have` bytes are already read.
@(private)
detect_epub :: proc(c: ^Run, index: int, fd: i32, opened: Meta, head: []u8, have: int) -> anydoc.Item {
	l := c.req.limits
	b := &c.batch.budget
	size := u64(opened.size)
	marker := anydoc.epub_early_bytes(size)
	if more := marker - u64(have); more > 0 {
		if !anydoc.charge_input(b, l, more) || !anydoc.charge_work(b, l, more) {return {failure = .Limit}}
		got, rf := read_exact(fd, head[have:int(marker)], b, l)
		if rf != .None {return {failure = rf}}
		if u64(got) != more {return {failure = .Io}}
	}
	prefix := head[:int(marker)]
	if marker != anydoc.EPUB_MARKER_BYTES || !anydoc.epub_marker_ok(prefix) {
		return {failure = .Unsupported, input_bytes = size}
	}
	input, lf := load_input(c, index, fd, opened, {}, prefix)
	defer delete(input, c.allocator)
	if lf != .None {return {failure = lf}}
	if of := epub_detect(input, b, l, c.allocator); of != .None {return {failure = of}}
	return {format = .Epub, input_bytes = size}
}

// Convert applies the same marker to the full input after its own reads, debiting the
// examined bytes once. A mismatch is Unsupported at full input cost.
@(private)
convert_marker :: proc(input: []u8, b: ^anydoc.Budget, l: anydoc.Limits) -> anydoc.Failure {
	marker := anydoc.epub_early_bytes(u64(len(input)))
	if !anydoc.charge_work(b, l, marker) {return .Limit}
	if marker != anydoc.EPUB_MARKER_BYTES || !anydoc.epub_marker_ok(input[:int(marker)]) {return .Unsupported}
	return .None
}

// ---- reader session ---------------------------------------------------------------------

// Book and Summary keep stable addresses: the session lives in the caller's frame.
@(private)
Epub_Session :: struct {
	heap:    Bounded,
	book:    epub.Book,
	summary: epub.Summary,
	opened:  bool,
}

@(private)
epub_session_make :: proc(parent: runtime.Allocator, ceiling: u64) -> Epub_Session {
	return Epub_Session{heap = bounded_make(parent, ceiling)}
}

// Destroy even an empty summary, close then destroy an opened book. Safe to repeat.
@(private)
epub_session_close :: proc(s: ^Epub_Session) {
	epub.summary_destroy(&s.summary)
	if s.opened {
		epub.close(&s.book)
		epub.destroy(&s.book)
		s.opened = false
	}
}

// The reader's closed codes, as they exist at the pin. Unsupported has no production
// path there and is not invented here; encrypted or descriptor-only members surface as
// Corrupt. A refused heap request is the item limit, any other exhaustion is allocation.
@(private)
epub_failure :: proc(code: epub.Error, refused: bool) -> anydoc.Failure {
	#partial switch code {
	case .None:
		return .None
	case .Limit, .Exhausted:
		return .Limit
	case .Out_Of_Memory:
		if refused {return .Limit}
		return .Allocation
	}
	return .Malformed
}

// Debit the open price, open the archive and require at least one spine occurrence.
@(private)
epub_open :: proc(s: ^Epub_Session, input: []u8, b: ^anydoc.Budget, l: anydoc.Limits) -> (occurrences: u64, f: anydoc.Failure) {
	if !anydoc.charge_work(b, l, anydoc.epub_open_price(u64(len(input)))) {return 0, .Limit}
	cause := epub.open_bytes(&s.book, input, EPUB_BOOK_NAME, {}, bounded_allocator(&s.heap))
	if cause.code != .None {return 0, epub_failure(cause.code, s.heap.refused)}
	s.opened = true
	n := u64(epub.count(&s.book))
	if n == 0 {return 0, .Malformed}
	return n, .None
}

// Detect: the book must open and index with a spine. Nothing is imported or charged for it.
@(private)
epub_detect :: proc(input: []u8, b: ^anydoc.Budget, l: anydoc.Limits, parent: runtime.Allocator) -> anydoc.Failure {
	s := epub_session_make(parent, anydoc.EPUB_HEAP_CEILING)
	defer epub_session_close(&s)
	_, f := epub_open(&s, input, b, l)
	return f
}

// Convert: open, import every spine occurrence once, then publish a bounded prefix.
@(private)
epub_convert :: proc(input, out: []u8, b: ^anydoc.Budget, l: anydoc.Limits, parent: runtime.Allocator) -> anydoc.Convert_Result {
	s := epub_session_make(parent, anydoc.EPUB_HEAP_CEILING)
	defer epub_session_close(&s)
	occurrences, f := epub_open(&s, input, b, l)
	if f != .None {return {failure = f}}
	if occurrences > anydoc.EPUB_MAX_OCCURRENCES {return {failure = .Limit}}
	if !anydoc.charge_work(b, l, anydoc.epub_import_price(u64(len(input)), occurrences)) {return {failure = .Limit}}
	cause := epub.import_all(&s.book, &s.summary)
	if cause.code != .None {return {failure = epub_failure(cause.code, s.heap.refused)}}
	view := epub.summary_view(&s.summary)
	n := int(occurrences)
	if len(view.pages) != n || len(view.index.paths) != n || len(view.index.titles) != n {return {failure = .Malformed}}
	return epub_write_pages(view.pages, out, b, l)
}

// ---- page writer --------------------------------------------------------------------------

@(private)
LF_BYTE := [1]u8{'\n'}

// Charge a write before it is copied, and only when the sink will take it whole.
@(private)
put_charged :: proc(s: ^anydoc.Sink, bytes: []u8, content: bool, b: ^anydoc.Budget, l: anydoc.Limits) -> bool {
	if !s.full && len(bytes) <= len(s.buf) - s.len {
		if !anydoc.charge_work(b, l, u64(len(bytes))) {return false}
	}
	anydoc.sink_put(s, bytes, content)
	return true
}

// Join non-empty pages, in order, with two LF bytes and no framing. Every page is charged
// and strictly validated even after the sink is full, so a later failure still fails the
// item. The published prefix ends on a complete scalar and `omitted` marks any dropped
// content. Bytes written stay charged through `charged` even when the item fails.
epub_write_pages :: proc(pages: []string, out: []u8, b: ^anydoc.Budget, l: anydoc.Limits) -> anydoc.Convert_Result {
	sink := anydoc.Sink {
		buf    = out,
		active = true,
	}
	seen := false
	for page in pages {
		if !anydoc.charge_work(b, l, u64(len(page))) {return {charged = sink.high, failure = .Limit}}
		if !utf8.valid_string(page) {return {charged = sink.high, failure = .Malformed}}
		if len(page) == 0 {continue}
		if seen {
			for _ in 0 ..< 2 {
				if !put_charged(&sink, LF_BYTE[:], false, b, l) {return {charged = sink.high, failure = .Limit}}
			}
		}
		seen = true
		for i := 0; i < len(page) && !sink.full; {
			_, width := utf8.decode_rune_in_string(page[i:])
			if !put_charged(&sink, transmute([]u8)(page[i:i + width]), true, b, l) {return {charged = sink.high, failure = .Limit}}
			i += width
		}
		if sink.full {sink.omitted = true}
	}
	if !seen {return {charged = sink.high, failure = .Missing_Text}}
	return {length = sink.len, charged = sink.high, truncated = sink.omitted}
}
