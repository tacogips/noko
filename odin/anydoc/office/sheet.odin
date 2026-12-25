// Worksheets: cells joined by tab, rows by line feed, shared strings rendered in place.
package anydoc_office

import "base:runtime"
import "core:slice"
import anydoc ".."

@(private)
CACHE_SLOTS :: 4096
@(private)
CACHE_BYTES :: 256 * 1024

// The content of one `si` element, as offsets into the shared strings part.
@(private)
Span :: struct {
	start, end: u32,
}

@(private)
Cached :: struct {
	key:                    u32, // string index + 1, 0 when free
	start, content, length: u32, // in Cache.bytes; content ends at the last visible character
	kept:                   bool, // false: the value had no room and is rendered each time
}

// Flat values of shared strings, rendered into their first cell and copied for later references. The zero
// value caches nothing. At most CACHE_SLOTS records and CACHE_BYTES bytes per workbook.
@(private)
Cache :: struct {
	slots:  []Cached, // direct mapped by string index; the first to arrive stays
	bytes:  []u8,
	used:   int,
	parses: int, // renderings of a span, for the tests
}

// What every sheet of one workbook shares. All of it is owned by sheets_convert.
@(private)
Shared :: struct {
	part:  []u8,
	table: []Span,
	cache: Cache,
}

// `count` strings in a part of `size` bytes. Release with cache_destroy and `allocator`.
@(private)
cache_make :: proc(count, size: int, allocator: runtime.Allocator) -> (cache: Cache, ok: bool) {
	if count == 0 {return {}, true}
	slots, serr := make([]Cached, min(count, CACHE_SLOTS), allocator)
	if serr != nil {return {}, false}
	bytes, berr := make([]u8, min(size, CACHE_BYTES), allocator)
	if berr != nil {
		delete(slots, allocator)
		return {}, false
	}
	return Cache{slots = slots, bytes = bytes}, true
}

@(private)
cache_destroy :: proc(cache: ^Cache, allocator: runtime.Allocator) {
	delete(cache.slots, allocator)
	delete(cache.bytes, allocator)
	cache^ = {}
}

// One scan that counts `si` elements (and checks every character) or, with `table`, fills
// their spans.
@(private)
shared_scan :: proc(part: []u8, table: []Span) -> (count: int, f: anydoc.Failure) {
	x, made := xml_make(part)
	if !made {return 0, .Malformed}
	inside, start := 0, 0
	for {
		before := x.pos
		t, ok := xml_next(&x)
		if !ok {return 0, .Malformed}
		switch t.kind {
		case .End:
			return count, .None
		case .Open, .Empty:
			if t.name != "si" {continue}
			if inside != 0 {return 0, .Malformed}
			if t.kind == .Open {
				inside, start = x.depth, x.pos
				continue
			}
			if count < len(table) {table[count] = {}}
			count += 1
		case .Close:
			if inside == 0 || x.depth + 1 != inside {continue}
			// `part` is at most MAX_INFLATED bytes, so both offsets fit.
			if count < len(table) {table[count] = Span{u32(start), u32(before)}}
			count += 1
			inside = 0
		case .Text, .Cdata:
			if table == nil && !token_valid(t) {return 0, .Malformed}
		}
	}
}

// Exactly one span per string, owned by the caller. Nil when there is none or on failure.
@(private)
shared_table :: proc(part: []u8, allocator: runtime.Allocator) -> (table: []Span, f: anydoc.Failure) {
	count, cf := shared_scan(part, nil)
	if cf != .None || count == 0 {return nil, cf}
	spans, err := make([]Span, count, allocator)
	if err != nil || len(spans) != count {
		delete(spans, allocator)
		return nil, .Allocation
	}
	if _, ff := shared_scan(part, spans); ff != .None {
		delete(spans, allocator)
		return nil, ff
	}
	return spans, .None
}

// "C7" is column 3. One to three capital letters, then one to seven digits, nothing else.
@(private)
column_of :: proc(ref: string) -> (column: int, ok: bool) {
	i := 0
	for i < len(ref) && ref[i] >= 'A' && ref[i] <= 'Z' {
		if i == 3 {return 0, false}
		column = column * 26 + int(ref[i] - 'A') + 1
		i += 1
	}
	if i == 0 {return 0, false}
	digits := len(ref) - i
	if digits < 1 || digits > 7 {return 0, false}
	for ; i < len(ref); i += 1 {
		if ref[i] < '0' || ref[i] > '9' {return 0, false}
	}
	if column > MAX_COLUMN {return 0, false}
	return column, true
}

// The `t` elements below the current position without the phonetic runs, up to the close of
// the element at depth `floor`, or to the end of a fragment when `floor` is 0.
@(private)
rich_text :: proc(x: ^Xml, floor: int, o: ^Out) -> anydoc.Failure {
	text_depth, skip_depth := 0, 0
	for {
		t, ok := xml_next(x)
		if !ok {return .Malformed}
		switch t.kind {
		case .End:
			return .None if floor == 0 else .Malformed
		case .Open:
			if skip_depth != 0 {continue}
			if t.name == "rPh" {
				skip_depth = x.depth
			} else if text_depth == 0 && t.name == "t" {
				text_depth = x.depth
			}
		case .Empty:
		case .Close:
			if x.depth < floor {return .None}
			if x.depth + 1 == skip_depth {skip_depth = 0}
			if x.depth + 1 == text_depth {text_depth = 0}
		case .Text, .Cdata:
			if skip_depth != 0 || text_depth == 0 {
				if !x.checked && !token_valid(t) {return .Malformed}
				continue
			}
			if !out_token(o, t) {return .Malformed}
		}
	}
}

// The content of the `v` element just opened: printed, or read as a shared string index.
@(private)
value_text :: proc(
	x: ^Xml,
	is_index: bool,
	s: ^Shared,
	o: ^Out,
	b: ^anydoc.Budget,
	l: anydoc.Limits,
) -> anydoc.Failure {
	floor := x.depth
	index: u64
	digits := 0
	for {
		t, ok := xml_next(x)
		if !ok || t.kind == .End {return .Malformed}
		if t.kind == .Close && x.depth < floor {break}
		if t.kind != .Text && t.kind != .Cdata {continue}
		if !is_index {
			if !out_token(o, t) {return .Malformed}
			continue
		}
		c := chars_of(t)
		for {
			r, char_ok, end := chars_next(&c)
			if end {break}
			if !char_ok || r < '0' || r > '9' {return .Malformed}
			// index < len(s.table) before the step, so this cannot wrap.
			index = index * 10 + u64(r - '0')
			if index >= u64(len(s.table)) {return .Malformed}
			digits += 1
		}
	}
	if !is_index {return .None}
	if digits == 0 {return .Malformed}
	return shared_text(index, s, o, b, l)
}

@(private)
shared_text :: proc(index: u64, s: ^Shared, o: ^Out, b: ^anydoc.Budget, l: anydoc.Limits) -> anydoc.Failure {
	index := index
	if MUTANT == "next_string" {index += 1}
	if index >= u64(len(s.table)) {return .Malformed}
	// Lost output stays lost: only the index is checked then.
	if o.sink.omitted {return .None}
	span := s.table[index]
	raw, ok := cut(s.part, u64(span.start), u64(span.end) - u64(span.start))
	if !ok {return .Malformed}
	// A cached value costs the same work units as its first rendering.
	if MUTANT != "free_strings" && !anydoc.charge_work(b, l, u64(len(raw))) {return .Limit}
	cache := &s.cache
	if len(cache.slots) == 0 {return span_text(cache, raw, o)}
	// index < len(s.table), which fits u32 because a span is offsets into a capped part.
	key := u32(index) + 1
	slot := &cache.slots[index % u64(len(cache.slots))]
	if slot.key == key && slot.kept {
		cached_text(o, cache.bytes[slot.start:][:slot.length], int(slot.content))
		return .None
	}
	// The cell is rendered once; a first arrival is then copied from it.
	start := o.sink.len
	if f := span_text(cache, raw, o); f != .None {return f}
	if slot.key == 0 {cache_keep(cache, slot, key, o, start)}
	return .None
}

// A balanced piece of a part that was already checked for UTF-8 and for its characters.
@(private)
span_text :: proc(cache: ^Cache, raw: []u8, o: ^Out) -> anydoc.Failure {
	cache.parses += 1
	x := Xml {
		data    = raw,
		checked = true,
	}
	return rich_text(&x, 0, o)
}

// Records what a miss wrote into the cell that began at `start`, before out_end trims it.
// A value the cell did not take whole leaves the slot free. A value without room in the
// cache takes the slot and is rendered each time.
@(private)
cache_keep :: proc(cache: ^Cache, slot: ^Cached, key: u32, o: ^Out, start: int) {
	sink := o.sink
	if !sink.active || sink.full || sink.omitted {return}
	slot^ = {key = key}
	length := sink.len - start
	if length > len(cache.bytes) - cache.used {return}
	copy(cache.bytes[cache.used:], sink.buf[start:sink.len])
	// out_begin set the mark to `start` and only visible characters moved it.
	slot.start, slot.content, slot.length = u32(cache.used), u32(o.mark - start), u32(length)
	slot.kept = true
	cache.used += length
}

// What out_rune would have written for a cached value into an open cell: the content up to
// a whole character, then its trailing spaces, which fill the sink without being a loss.
@(private)
cached_text :: proc(o: ^Out, value: []u8, content: int) {
	s := o.sink
	start := s.len
	room := 0 if s.full else len(s.buf) - s.len
	take := content
	if take > room {
		take = room
		for take > 0 && value[take] & 0xc0 == 0x80 {take -= 1}
		s.full, s.omitted = true, true
	}
	s.len += copy(s.buf[s.len:], value[:take])
	tail := len(value) - content
	if tail > 0 && !s.full {
		fit := min(tail, len(s.buf) - s.len)
		s.len += copy(s.buf[s.len:], value[content:][:fit])
		if fit < tail {s.full = true}
	}
	s.high = max(s.high, s.len)
	if content > 0 {
		o.any, o.some = true, true
		if !s.omitted {o.mark = start + content}
	}
}

// The tabs between two columns: what fits at once, then the first that does not. The debit
// covers exactly those, so a wide gap is paid for and nothing after a loss is.
@(private)
put_tabs :: proc(s: ^anydoc.Sink, count: int, b: ^anydoc.Budget, l: anydoc.Limits) -> bool {
	room := 0 if s.full else len(s.buf) - s.len
	if !anydoc.charge_work(b, l, u64(min(count, room + 1))) {return false}
	fit := min(count, room)
	slice.fill(s.buf[s.len:][:fit], '\t')
	s.len += fit
	s.high = max(s.high, s.len)
	if fit < count {anydoc.sink_put_string(s, "\t")}
	return true
}

// The rest of the cell just opened. Whichever of `v` and `is` comes first is used.
@(private)
cell_text :: proc(
	x: ^Xml,
	is_index: bool,
	s: ^Shared,
	o: ^Out,
	b: ^anydoc.Budget,
	l: anydoc.Limits,
) -> anydoc.Failure {
	floor := x.depth
	used := false
	for {
		t, ok := xml_next(x)
		if !ok || t.kind == .End {return .Malformed}
		// A shared string cell needs its index.
		if t.kind == .Close && x.depth < floor {return .Malformed if is_index && !used else .None}
		if t.kind == .Text || t.kind == .Cdata {
			if !token_valid(t) {return .Malformed}
			continue
		}
		if used || (t.kind != .Open && t.kind != .Empty) {continue}
		if t.name == "v" {
			used = true
			if t.kind == .Empty {
				if is_index {return .Malformed}
				continue
			}
			if f := value_text(x, is_index, s, o, b, l); f != .None {return f}
		} else if t.name == "is" && !is_index {
			used = true
			if t.kind == .Empty {continue}
			if f := rich_text(x, x.depth, o); f != .None {return f}
		}
	}
}

// One worksheet. `rows` counts printed rows across all sheets.
@(private)
sheet_text :: proc(
	sheet: []u8,
	s: ^Shared,
	o: ^Out,
	rows: ^u64,
	b: ^anydoc.Budget,
	l: anydoc.Limits,
) -> anydoc.Failure {
	x, made := xml_make(sheet)
	if !made {return .Malformed}
	data_depth, row_depth := 0, 0
	previous := 0
	started := false
	for {
		t, ok := xml_next(&x)
		if !ok {return .Malformed}
		switch t.kind {
		case .End:
			return .None
		case .Close:
			if x.depth + 1 == row_depth {row_depth = 0}
			if x.depth + 1 == data_depth {data_depth = 0}
		case .Open, .Empty:
			if data_depth == 0 {
				if t.kind == .Open && t.name == "sheetData" {data_depth = x.depth}
				continue
			}
			if row_depth == 0 {
				if t.kind == .Open && t.name == "row" {
					row_depth, previous, started = x.depth, 0, false
				}
				continue
			}
			if t.name != "c" {continue}
			column := previous + 1
			if ref, found := attribute(t.attrs, "r"); found {
				named, named_ok := column_of(ref)
				if !named_ok {return .Malformed}
				column = named
			}
			if column <= previous || column > MAX_COLUMN {return .Malformed}
			if !started {
				if rows^ > 0 {anydoc.sink_put_string(o.sink, "\n")}
				rows^ += 1
				started = true
			}
			gap := column - max(previous, 1)
			if gap > 0 && !o.sink.omitted && !put_tabs(o.sink, gap, b, l) {return .Limit}
			previous = column
			kind, _ := attribute(t.attrs, "t")
			if t.kind == .Empty {
				if kind == "s" {return .Malformed}
				continue
			}
			o.flat, o.gap = true, ""
			out_begin(o)
			f := cell_text(&x, kind == "s", s, o, b, l)
			out_end(o)
			o.flat = false
			if f != .None {return f}
		case .Text, .Cdata:
			if !token_valid(t) {return .Malformed}
		}
	}
}
