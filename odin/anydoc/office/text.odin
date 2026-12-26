// The bounded output writer and the text walker of Word, PowerPoint and OpenDocument parts.
package anydoc_office

import anydoc ".."

@(private)
Out :: struct {
	sink: ^anydoc.Sink, // lifetime: the frame of convert
	gap:  string, // written before the first visible character of the next section
	mark: int, // end of the last visible character
	some: bool, // a section already produced text
	any:  bool, // this section produced text
	line: bool, // the last character was a line feed
	flat: bool, // sheet cell: whitespace becomes one space each
}

@(private)
out_begin :: proc(o: ^Out) {
	o.any = false
	o.line = false
	o.mark = o.sink.len
}

@(private)
out_rune :: proc(o: ^Out, r: rune) {
	r := r
	if r == 0x7f || (r >= 0x80 && r <= 0x9f) {return}
	if o.flat {
		if r == '\t' || r == '\r' || r == '\n' {r = ' '}
	} else if r == '\r' {
		r = '\n'
	}
	white := r == ' ' || r == '\t' || r == '\n'
	if !o.any {
		if white {return}
		if o.some {anydoc.sink_put_string(o.sink, o.gap, false)}
	}
	anydoc.sink_put_rune(o.sink, r, !white)
	o.line = r == '\n'
	if !white {
		o.any = true
		o.some = true
		if !o.sink.omitted {o.mark = o.sink.len}
	}
}

// A line feed, unless the section is empty or already ends in one.
@(private)
out_break :: proc(o: ^Out) {
	if o.any && !o.line {out_rune(o, '\n')}
}

// Drop trailing whitespace. The sink reopens, because only whitespace can have filled it
// when nothing was omitted.
@(private)
out_end :: proc(o: ^Out) {
	if o.sink.omitted {return}
	o.sink.len = o.mark
	if MUTANT != "stay_full" {o.sink.full = false}
}

// Every character of one Text or Cdata token. False is Malformed.
@(private)
out_token :: proc(o: ^Out, t: Token) -> bool {
	c := chars_of(t)
	for {
		r, ok, end := chars_next(&c)
		if end {return true}
		if !ok {return false}
		out_rune(o, r)
	}
}

@(private)
Flavor :: enum u8 {
	Word,
	Slide,
	Open_Document,
}

@(private)
takes_text :: proc(flavor: Flavor, name: string) -> bool {
	if flavor == .Open_Document {return name == "p" || name == "h"}
	return name == "t"
}

@(private)
ends_line :: proc(flavor: Flavor, name: string) -> bool {
	return name == "p" || (flavor == .Open_Document && name == "h")
}

@(private)
skipped :: proc(flavor: Flavor, name: string) -> bool {
	if flavor == .Open_Document {return name == "annotation" || name == "tracked-changes"}
	return name == "Fallback"
}

// Elements that stand for one character, written when they open.
@(private)
inline_element :: proc(flavor: Flavor, t: Token, o: ^Out) {
	switch flavor {
	case .Word, .Slide:
		switch t.name {
		case "br":
			out_rune(o, '\n')
		case "cr":
			if flavor == .Word {out_rune(o, '\n')}
		case "tab":
			// A tab with attributes is a tab stop of the paragraph format.
			for i in 0 ..< len(t.attrs) {
				if !is_space(t.attrs[i]) {return}
			}
			out_rune(o, '\t')
		case "noBreakHyphen":
			if flavor == .Word {out_rune(o, '-')}
		}
	case .Open_Document:
		switch t.name {
		case "line-break":
			out_rune(o, '\n')
		case "tab":
			out_rune(o, '\t')
		case "s":
			out_rune(o, ' ')
		}
	}
}

// One part. Two depths hold the state: where text started and where skipping started,
// 0 when off. The outermost element wins.
@(private)
xml_text :: proc(part: []u8, flavor: Flavor, o: ^Out) -> anydoc.Failure {
	x, made := xml_make(part)
	if !made {return .Malformed}
	text_depth, skip_depth := 0, 0
	for {
		t, ok := xml_next(&x)
		if !ok {return .Malformed}
		switch t.kind {
		case .End:
			return .None
		case .Open:
			if skip_depth != 0 {continue}
			if skipped(flavor, t.name) {
				skip_depth = x.depth
				continue
			}
			if text_depth == 0 && takes_text(flavor, t.name) {text_depth = x.depth}
			inline_element(flavor, t, o)
		case .Empty:
			if skip_depth == 0 {inline_element(flavor, t, o)}
		case .Close:
			// The closed element was one level below the depth after it.
			if skip_depth != 0 {
				if x.depth + 1 == skip_depth {skip_depth = 0}
				continue
			}
			if x.depth + 1 == text_depth {text_depth = 0}
			if ends_line(flavor, t.name) {out_break(o)}
		case .Text, .Cdata:
			if skip_depth != 0 || (text_depth == 0 && MUTANT != "keep_deleted") {
				if !token_valid(t) {return .Malformed}
				continue
			}
			if !out_token(o, t) {return .Malformed}
		}
	}
}
