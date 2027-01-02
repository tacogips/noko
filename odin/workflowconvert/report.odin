package workflowconvert

// Text and JSON reports. They carry no prompt text. One writer counts and
// writes, so the size of a report is known before any byte of it is allocated.

import "core:unicode/utf8"

@(private)
MAX_SHOWN :: 256
// A path is cut only at the longest path the host accepts.
@(private)
MAX_SHOWN_PATH :: 4096
// The longest report one call writes. A larger one fails as a whole: no
// finding is ever left out.
MAX_REPORT_BYTES :: 16 << 20

// Counts every byte and writes those that fit in buf, which may be empty.
@(private)
Sink :: struct {
	buf: []u8,
	n:   int,
}

@(private)
put :: proc "contextless" (out: ^Sink, text: string) {
	if out.n < len(out.buf) {
		copy(out.buf[out.n:], text)
	}
	out.n += len(text)
}

@(private)
put_byte :: proc "contextless" (out: ^Sink, c: u8) {
	if out.n < len(out.buf) {
		out.buf[out.n] = c
	}
	out.n += 1
}

// The escaping of workflowcli.write_string, which only writes to a builder.
@(private)
put_json :: proc "contextless" (out: ^Sink, text: string) {
	hex := "0123456789abcdef"
	put_byte(out, '"')
	start := 0
	for i in 0 ..< len(text) {
		c := text[i]
		if c >= 0x20 && c != '"' && c != '\\' {
			continue
		}
		put(out, text[start:i])
		start = i + 1
		switch c {
		case '"': put(out, "\\\"")
		case '\\': put(out, "\\\\")
		case '\n': put(out, "\\n")
		case '\r': put(out, "\\r")
		case '\t': put(out, "\\t")
		case '\b': put(out, "\\b")
		case '\f': put(out, "\\f")
		case:
			put(out, "\\u00")
			put_byte(out, hex[c >> 4])
			put_byte(out, hex[c & 15])
		}
	}
	put(out, text[start:])
	put_byte(out, '"')
}

// A user value on one line: cut on a rune boundary, controls replaced.
@(private)
write_safe :: proc "contextless" (out: ^Sink, value: string, limit := MAX_SHOWN) {
	shown := value
	if len(shown) > limit {
		end := limit
		for end > 0 && !utf8.rune_start(shown[end]) {
			end -= 1
		}
		shown = shown[:end]
	}
	for i in 0 ..< len(shown) {
		c := shown[i]
		put_byte(out, '?' if c < 0x20 || c == 0x7f else c)
	}
}

@(private)
shown_id :: proc "contextless" (id: string) -> string {
	return id if id != "" else "(unknown)"
}

@(private)
write_line :: proc "contextless" (out: ^Sink, label: string, finding: Finding) {
	put(out, "  ")
	put(out, label)
	put_byte(out, ' ')
	put(out, code_name(finding.code))
	put(out, ": ")
	write_safe(out, finding.where_)
	if finding.field != "" {
		put(out, ", ")
		write_safe(out, finding.field)
	}
	if finding.detail != "" {
		put(out, ": ")
		write_safe(out, finding.detail)
	}
	put_byte(out, '\n')
}

// The block of one result. A non-empty refusals list makes it a refused one.
// unpublished writes the notes as refuse_result would leave them, without the
// input being changed.
@(private)
write_text_entry :: proc "contextless" (out: ^Sink, source, id, file: string, notes, refusals: []Finding, written: bool, unpublished := false) {
	switch {
	case len(refusals) > 0:
		put(out, "refused ")
		write_safe(out, shown_id(id))
		put(out, " (")
		write_safe(out, source, MAX_SHOWN_PATH)
		put_byte(out, ')')
	case written:
		put(out, "converted ")
		write_safe(out, shown_id(id))
		put(out, " -> ")
		write_safe(out, file, MAX_SHOWN_PATH)
	case:
		put(out, "convertible ")
		write_safe(out, shown_id(id))
	}
	put_byte(out, '\n')
	for finding in notes {
		if unpublished && finding.code == .Result_Limit {
			continue
		}
		write_line(out, "note", finding)
	}
	for finding in refusals {
		write_line(out, "refused", finding)
	}
}

@(private)
write_findings :: proc "contextless" (out: ^Sink, findings: []Finding, unpublished := false) {
	put_byte(out, '[')
	first := true
	for finding in findings {
		if unpublished && finding.code == .Result_Limit {
			continue
		}
		if !first {
			put_byte(out, ',')
		}
		first = false
		put(out, `{"code":`)
		put_json(out, code_name(finding.code))
		put(out, `,"detail":`)
		put_json(out, finding.detail)
		put(out, `,"field":`)
		put_json(out, finding.field)
		put(out, `,"where":`)
		put_json(out, finding.where_)
		put_byte(out, '}')
	}
	put_byte(out, ']')
}

@(private)
write_json_entry :: proc "contextless" (out: ^Sink, source, id, file: string, notes, refusals: []Finding, unpublished := false) {
	if len(refusals) == 0 {
		put(out, `{"file":`)
		if file == "" {
			put(out, "null")
		} else {
			put_json(out, file)
		}
		put(out, `,"id":`)
		put_json(out, id)
		put(out, `,"notes":`)
		write_findings(out, notes)
	} else {
		put(out, `{"id":`)
		put_json(out, id)
		put(out, `,"notes":`)
		write_findings(out, notes, unpublished)
		put(out, `,"reasons":`)
		write_findings(out, refusals)
	}
	put(out, `,"source":`)
	put_json(out, source)
	put_byte(out, '}')
}

@(private)
JSON_OPEN :: `{"converted":[`
@(private)
JSON_MIDDLE :: `],"refused":[`
@(private)
JSON_CLOSE :: "]}\n"

@(private)
write_all_results :: proc "contextless" (out: ^Sink, sources: []Source, results: []Result, json, written: bool) {
	if !json {
		for result in results {
			write_text_entry(out, sources[result.source].name, result.id, result.file, result.notes[:], result.refusals[:], written)
		}
		return
	}
	put(out, JSON_OPEN)
	for refused, pass in ([2]bool{false, true}) {
		if pass == 1 {
			put(out, JSON_MIDDLE)
		}
		first := true
		for result in results {
			if (len(result.refusals) > 0) != refused {
				continue
			}
			if !first {
				put_byte(out, ',')
			}
			first = false
			write_json_entry(out, sources[result.source].name, result.id, result.file, result.notes[:], result.refusals[:])
		}
	}
	put(out, JSON_CLOSE)
}

// The length of one entry, or of one text block, as the report would write it.
@(private)
entry_size :: proc "contextless" (source, id, file: string, notes, refusals: []Finding, json, written, unpublished: bool) -> int {
	count := Sink{}
	if json {
		write_json_entry(&count, source, id, file, notes, refusals, unpublished)
	} else {
		write_text_entry(&count, source, id, file, notes, refusals, written, unpublished)
	}
	return count.n
}

// The most bytes the report can take, whatever happens to each publication.
// planned[i] is the file result i would be written to and names[i] its file
// name, both empty for a result that is not going to be written; planned may be
// nil when nothing is written at all. ok is false past MAX_REPORT_BYTES.
// Nothing is allocated.
//
// JSON puts one comma between neighbours of the same array, so the length
// depends on which arrays already hold an entry. best[s] is the longest report
// so far that leaves the set s of non-empty arrays (bit 0 converted, bit 1
// refused), -1 when no outcome reaches s. Text has no arrays and stays at 0.
report_capacity :: proc "contextless" (sources: []Source, results: []Result, planned, names: []string, json: bool) -> (size: int, ok: bool) {
	written := planned != nil
	best := [4]int{0, -1, -1, -1}
	if json {
		envelope := Sink{}
		put(&envelope, JSON_OPEN)
		put(&envelope, JSON_MIDDLE)
		put(&envelope, JSON_CLOSE)
		best[0] = envelope.n
	}
	for result, i in results {
		source := sources[result.source].name
		notes, refusals := result.notes[:], result.refusals[:]
		sizes: [2]int
		arrays: [2]int
		count := 1
		if written && planned[i] != "" && len(refusals) == 0 {
			sizes[0] = entry_size(source, result.id, planned[i], notes, nil, json, written, false)
			// The longer of the two codes a publication can end with.
			slot := [1]Finding{{.Output_Exists, "document", "", names[i]}}
			sizes[1] = entry_size(source, result.id, "", notes, slot[:], json, written, true)
			arrays[1] = 1
			count = 2
		} else {
			sizes[0] = entry_size(source, result.id, result.file, notes, refusals, json, written, false)
			arrays[0] = 1 if len(refusals) > 0 else 0
		}
		next := [4]int{-1, -1, -1, -1}
		for k in 0 ..< count {
			bit := 1 << uint(arrays[k]) if json else 0
			for longest, state in best {
				if longest < 0 {
					continue
				}
				comma := 1 if state & bit != 0 else 0
				if sizes[k] > MAX_REPORT_BYTES - longest - comma {
					return 0, false
				}
				to := state | bit
				next[to] = max(next[to], longest + sizes[k] + comma)
			}
		}
		best = next
	}
	return max(best[0], best[1], best[2], best[3]), true
}

// Writes the report into buf, which holds at least the report_capacity bytes.
// Nothing is allocated. The string borrows buf; ok is false when it did not fit.
write_report :: proc "contextless" (buf: []u8, sources: []Source, results: []Result, json, written: bool) -> (report: string, ok: bool) {
	out := Sink{buf = buf}
	write_all_results(&out, sources, results, json, written)
	if out.n > len(buf) {
		return "", false
	}
	return string(buf[:out.n]), true
}

@(private)
format :: proc(sources: []Source, results: []Result, json, written: bool, a := context.allocator) -> (string, bool) {
	count := Sink{}
	write_all_results(&count, sources, results, json, written)
	if count.n > MAX_REPORT_BYTES {
		return "", false
	}
	buf, err := make([]u8, count.n, a)
	if err != nil {
		return "", false
	}
	// lifetime: the report belongs to a.
	return write_report(buf, sources, results, json, written)
}

// false when memory ran out or past MAX_REPORT_BYTES. The string belongs to a.
format_text :: proc(sources: []Source, results: []Result, written: bool, a := context.allocator) -> (string, bool) {
	return format(sources, results, false, written, a)
}

// One compact line. false when memory ran out or past MAX_REPORT_BYTES. The
// string belongs to a.
format_json :: proc(sources: []Source, results: []Result, a := context.allocator) -> (string, bool) {
	return format(sources, results, true, false, a)
}
