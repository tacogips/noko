package anydoc

import "core:unicode/utf8"

// The one bounded output sink. `buf` is a slice of the batch arena whose length is the
// output allowance. A unit that does not fit whole is never written and nothing is
// written after it: the published prefix ends on a complete unit (UTF-8 scalar or an
// atomic escape such as <br>). `omitted` records real content that did not fit.
// Whitespace that may still be trimmed is put with content=false.
Sink :: struct {
	buf:     []u8,
	len:     int,
	high:    int, // most bytes ever written, charged even if rolled back
	full:    bool,
	omitted: bool,
	active:  bool, // false: validation pass, nothing is written
}

sink_put :: proc(s: ^Sink, bytes: []u8, content := true) {
	if !s.active || len(bytes) == 0 {return}
	if s.full {
		if content {s.omitted = true}
		return
	}
	if len(bytes) > len(s.buf) - s.len {
		s.full = true
		if content {s.omitted = true}
		return
	}
	copy(s.buf[s.len:], bytes)
	s.len += len(bytes)
	s.high = max(s.high, s.len)
}

// ASCII structure is written one byte at a time so a cut lands on the longest prefix.
sink_put_string :: proc(s: ^Sink, text: string, content := true) {
	for i in 0 ..< len(text) {
		b := [1]u8{text[i]}
		sink_put(s, b[:], content)
	}
}

// An escape sequence (backslash pair, escaped pipe, <br>) is never cut in the middle.
sink_put_atomic :: proc(s: ^Sink, text: string, content := true) {
	sink_put(s, transmute([]u8)text, content)
}

sink_put_rune :: proc(s: ^Sink, r: rune, content := true) {
	enc, n := utf8.encode_rune(r)
	sink_put(s, enc[:n], content)
}

Convert_Result :: struct {
	length:    int, // bytes of Markdown published at the start of the output slice
	charged:   int, // bytes to charge to the batch output budget
	truncated: bool,
	failure:   Failure,
}

// Convert CSV, text or Markdown bytes into `out` (the length is the output allowance).
// Work is charged before each pass. One pass or two, fixed parser state, no per-cell
// allocation. Textual input is validated through EOF even after the output is full.
convert_textual :: proc(format: Format, input: []u8, out: []u8, b: ^Budget, l: Limits) -> Convert_Result {
	sink := Sink {
		buf    = out,
		active = true,
	}
	f: Failure
	switch format {
	case .Text, .Markdown:
		if !charge_work(b, l, u64(len(input))) {return {failure = .Limit}}
		f = text_pass(input, &sink)
	case .Csv:
		f = csv_convert(input, &sink, b, l)
	case .Rtf:
		if !magic_matches(.Rtf, input) {return {failure = .Malformed}}
		if !charge_work(b, l, u64(len(input))) {return {failure = .Limit}}
		f = rtf_convert(input, &sink)
	case .Pdf, .Epub, .Unknown, .Doc, .Docx, .Ppt, .Pptx, .Excel, .Odt, .Ods, .Odp:
		return {failure = .Unsupported}
	}
	if f != .None {return {charged = sink.high, failure = f}}
	return {length = sink.len, charged = sink.high, truncated = sink.omitted}
}

// Strict decoded text with BOM stripped and CR or CRLF normalized to LF.
Reader :: struct {
	data: []u8,
	pos:  int,
	lf:   [1]u8, // what a CR or CRLF is lent as
}

reader_make :: proc(input: []u8) -> Reader {
	r := Reader{data = input}
	if len(input) >= 3 && input[0] == 0xEF && input[1] == 0xBB && input[2] == 0xBF {r.pos = 3}
	return r
}

// One scalar. `raw` is the UTF-8 to copy (a one-byte LF for any newline form). It
// borrows the input or the reader and lasts until the next call on `r`.
// ok=false is malformed UTF-8 or a forbidden control: C0 except tab and LF, DEL, C1.
reader_next :: proc(r: ^Reader) -> (c: rune, raw: []u8, ok: bool, end: bool) {
	if r.pos >= len(r.data) {return 0, nil, true, true}
	start := r.pos
	b := r.data[start]
	if b == '\r' {
		r.pos += 1
		if r.pos < len(r.data) && r.data[r.pos] == '\n' {r.pos += 1}
		r.lf[0] = '\n'
		return '\n', r.lf[:], true, false
	}
	if b < 0x80 {
		r.pos += 1
		if b != '\t' && b != '\n' && (b < 0x20 || b == 0x7f) {return 0, nil, false, false}
		return rune(b), r.data[start:r.pos], true, false
	}
	sc, w := utf8.decode_rune(r.data[start:])
	if sc == utf8.RUNE_ERROR && w <= 1 {return 0, nil, false, false}
	if sc >= 0x80 && sc <= 0x9f {return 0, nil, false, false}
	r.pos += w
	return sc, r.data[start:r.pos], true, false
}

@(private)
text_pass :: proc(input: []u8, s: ^Sink) -> Failure {
	rd := reader_make(input)
	for {
		_, raw, ok, end := reader_next(&rd)
		if end {return .None}
		if !ok {return .Malformed}
		sink_put(s, raw)
	}
}

// ---- CSV ----------------------------------------------------------------------------

Csv_State :: enum u8 {
	Start_Field,
	Unquoted,
	Quoted,
	Quote_Seen,
}

// Two passes. Pass one validates the grammar and finds the widest record without
// writing. Pass two re-runs the same machine and renders. Quotes open only at field
// start, a quote inside a quoted field is doubled, and after a closing quote only a
// comma, a record end or EOF may follow. Pass two stops as soon as the sink is full.
@(private)
csv_convert :: proc(input: []u8, s: ^Sink, b: ^Budget, l: Limits) -> Failure {
	if !charge_work(b, l, u64(len(input))) {return .Limit}
	s.active = false
	width, f := csv_run(input, s, 0)
	if f != .None {return f}
	if width == 0 {return .None}
	// Pass two renders at most the sink capacity, so charge input plus that bound.
	if !charge_work(b, l, u64(len(input)) + u64(len(s.buf))) {return .Limit}
	s.active = true
	_, f = csv_run(input, s, width)
	return f
}

// Returns the widest record (fields) and the failure. width_in>0 renders.
@(private)
csv_run :: proc(input: []u8, s: ^Sink, width_in: u64) -> (width: u64, f: Failure) {
	render := width_in > 0
	rd := reader_make(input)
	state := Csv_State.Start_Field
	cur: u64 // completed fields in this record
	started := false
	rows: u64
	for {
		c, raw, ok, end := reader_next(&rd)
		if end {break}
		if !ok {return 0, .Malformed}
		if render && s.full {return width_in, .None}
		if !started {
			started = true
			if render {begin(s, rows)}
		}
		switch state {
		case .Start_Field:
			switch c {
			case '"':
				state = .Quoted
			case ',':
				csv_next_field(s, &cur, render)
			case '\n':
				csv_end_row(s, &width, &cur, &rows, render, width_in)
				started = false
			case:
				state = .Unquoted
				if render {csv_char(s, c, raw)}
			}
		case .Unquoted:
			switch c {
			case '"':
				return 0, .Malformed
			case ',':
				csv_next_field(s, &cur, render)
				state = .Start_Field
			case '\n':
				csv_end_row(s, &width, &cur, &rows, render, width_in)
				started, state = false, .Start_Field
			case:
				if render {csv_char(s, c, raw)}
			}
		case .Quoted:
			if c == '"' {
				state = .Quote_Seen
			} else if render {
				csv_char(s, c, raw)
			}
		case .Quote_Seen:
			switch c {
			case '"':
				state = .Quoted
				if render {sink_put_string(s, "\"")}
			case ',':
				csv_next_field(s, &cur, render)
				state = .Start_Field
			case '\n':
				csv_end_row(s, &width, &cur, &rows, render, width_in)
				started, state = false, .Start_Field
			case:
				return 0, .Malformed
			}
		}
	}
	if state == .Quoted {return 0, .Malformed}
	if started {
		width = max(width, cur + 1)
		if render && !s.full {finish(s, cur, width_in, rows)}
		rows += 1
	}
	if render {return width_in, .None}
	return width, .None
}

// Complete one field of the current record.
@(private)
csv_next_field :: proc(s: ^Sink, cur: ^u64, render: bool) {
	cur^ += 1
	if render {sink_put_string(s, " | ")}
}

// Complete the current record at a line feed.
@(private)
csv_end_row :: proc(s: ^Sink, width, cur, rows: ^u64, render: bool, width_in: u64) {
	width^ = max(width^, cur^ + 1)
	if render {finish(s, cur^, width_in, rows^)}
	rows^ += 1
	cur^ = 0
}

@(private)
begin :: proc(s: ^Sink, row: u64) {
	if row == 0 {sink_put_string(s, "| ")} else {sink_put_string(s, "\n| ")}
}

// End one record: close the last cell, pad to the widest record, and add the
// separator row after the first record (even when it is the only one).
@(private)
finish :: proc(s: ^Sink, fields_done: u64, columns: u64, row: u64) {
	sink_put_string(s, " |")
	for k := fields_done + 1; k < columns && !s.full; k += 1 {sink_put_string(s, "  |")}
	if row == 0 {
		sink_put_string(s, "\n|")
		for k: u64 = 0; k < columns && !s.full; k += 1 {sink_put_string(s, " --- |")}
	}
}

// Cell content: backslash is escaped before pipe, embedded LF becomes <br>.
@(private)
csv_char :: proc(s: ^Sink, c: rune, raw: []u8) {
	switch c {
	case '\\':
		sink_put_atomic(s, "\\\\")
	case '|':
		sink_put_atomic(s, "\\|")
	case '\n':
		sink_put_atomic(s, "<br>")
	case:
		sink_put(s, raw)
	}
}
