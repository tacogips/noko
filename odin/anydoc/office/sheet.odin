// Worksheets: cells joined by tab, rows by line feed, shared strings rendered in place.
package anydoc_office

import "base:runtime"
import anydoc ".."

// The content of one `si` element, as offsets into the shared strings part.
@(private)
Span :: struct {
	start, end: u32,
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
			if table != nil {continue}
			c := chars_of(t)
			for {
				_, char_ok, end := chars_next(&c)
				if end {break}
				if !char_ok {return 0, .Malformed}
			}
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
			if skip_depth != 0 || text_depth == 0 {continue}
			if !out_token(o, t) {return .Malformed}
		}
	}
}

// The content of the `v` element just opened: printed, or read as a shared string index.
@(private)
value_text :: proc(
	x: ^Xml,
	is_index: bool,
	strings: []u8,
	table: []Span,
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
			// index < len(table) before the step, so this cannot wrap.
			index = index * 10 + u64(r - '0')
			if index >= u64(len(table)) {return .Malformed}
			digits += 1
		}
	}
	if !is_index {return .None}
	if digits == 0 {return .Malformed}
	return shared_text(index, strings, table, o, b, l)
}

@(private)
shared_text :: proc(
	index: u64,
	strings: []u8,
	table: []Span,
	o: ^Out,
	b: ^anydoc.Budget,
	l: anydoc.Limits,
) -> anydoc.Failure {
	index := index
	if MUTANT == "next_string" {index += 1}
	if index >= u64(len(table)) {return .Malformed}
	// Lost output stays lost: only the index is checked then.
	if o.sink.omitted {return .None}
	span := table[index]
	raw, ok := cut(strings, u64(span.start), u64(span.end) - u64(span.start))
	if !ok {return .Malformed}
	if MUTANT != "free_strings" && !anydoc.charge_work(b, l, u64(len(raw))) {return .Limit}
	// A balanced piece of a part that was already checked for UTF-8.
	x := Xml {
		data = raw,
	}
	return rich_text(&x, 0, o)
}

// The rest of the cell just opened. Whichever of `v` and `is` comes first is used.
@(private)
cell_text :: proc(
	x: ^Xml,
	is_index: bool,
	strings: []u8,
	table: []Span,
	o: ^Out,
	b: ^anydoc.Budget,
	l: anydoc.Limits,
) -> anydoc.Failure {
	floor := x.depth
	used := false
	for {
		t, ok := xml_next(x)
		if !ok || t.kind == .End {return .Malformed}
		if t.kind == .Close && x.depth < floor {return .None}
		if used || (t.kind != .Open && t.kind != .Empty) {continue}
		if t.name == "v" {
			used = true
			if t.kind == .Empty {
				if is_index {return .Malformed}
				continue
			}
			if f := value_text(x, is_index, strings, table, o, b, l); f != .None {return f}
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
	sheet, strings: []u8,
	table: []Span,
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
			for i := max(previous, 1); i < column && !o.sink.omitted; i += 1 {
				anydoc.sink_put_string(o.sink, "\t")
			}
			previous = column
			if t.kind == .Empty {continue}
			kind, _ := attribute(t.attrs, "t")
			o.flat, o.gap = true, ""
			out_begin(o)
			f := cell_text(&x, kind == "s", strings, table, o, b, l)
			out_end(o)
			o.flat = false
			if f != .None {return f}
		case .Text, .Cdata:
		}
	}
}
