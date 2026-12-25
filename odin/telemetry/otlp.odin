package telemetry

// OTLP/HTTP JSON of one batch, written into a caller's buffer without any
// allocation. Identifiers are lowercase hex, 64-bit numbers decimal strings
// and enums numbers, as the OTLP JSON mapping requires.

import "core:unicode/utf8"

MIN_BODY :: 16 * 1024 // room for the frame and one span with every byte escaped

@(private)
FRAME_HEAD :: `{"resourceSpans":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":`
@(private)
FRAME_SCOPE :: `}}]},"scopeSpans":[{"scope":{"name":"noko-telemetry"},"spans":[`
@(private)
FRAME_TAIL :: `]}]}]}`

// The constant text of one span with all its attributes, rounded far up, and
// every variable field escaped at six bytes for one.
@(private)
SPAN_FIXED :: 1024
@(private)
SPAN_MAX :: SPAN_FIXED + 6 * (NAME_BYTES + 3 * SHORT_BYTES + COMPONENT_BYTES)

#assert(MIN_BODY > len(FRAME_HEAD) + len(FRAME_SCOPE) + len(FRAME_TAIL) + 6 * MAX_SERVICE + SPAN_MAX)

@(private)
Writer :: struct {
	buf: []u8,
	n:   int,
	ok:  bool,
}

// Writes whole spans from index first into dst, at most max_spans of them.
// taken is the number written and n the length of the body. Both are zero when
// no span fits or none is left.
encode_batch :: proc(r: ^Recorder, service: string, first, max_spans: int, dst: []u8) -> (n, taken: int) {
	total := recorder_len(r)
	if first < 0 || first >= total || max_spans < 1 || len(dst) <= len(FRAME_TAIL) {return 0, 0}
	// The closing bytes are reserved by writing against a shorter slice.
	w := Writer{buf = dst[:len(dst) - len(FRAME_TAIL)], ok = true}
	put(&w, FRAME_HEAD)
	put_string(&w, service)
	put(&w, FRAME_SCOPE)
	end := w.n
	for i := first; i < total && taken < max_spans; i += 1 {
		if taken > 0 {put(&w, ",")}
		put_span(&w, r, recorder_at(r, i))
		if !w.ok {break}
		taken += 1
		end = w.n
	}
	if taken == 0 {return 0, 0}
	n = end + copy(dst[end:], FRAME_TAIL)
	return
}

@(private)
put_span :: proc(w: ^Writer, r: ^Recorder, s: ^Span) {
	put(w, `{"traceId":"`)
	put_hex(w, r.trace[:])
	put(w, `","spanId":"`)
	put_hex(w, s.id[:])
	if !s.root {
		put(w, `","parentSpanId":"`)
		put_hex(w, s.parent[:])
	}
	put(w, `","flags":257,"name":`)
	put_string(w, text_of(&s.name))
	put(w, `,"kind":1,"startTimeUnixNano":"`)
	put_uint(w, s.start)
	put(w, `","endTimeUnixNano":"`)
	put_uint(w, s.end)
	put(w, `","attributes":[{"key":"operation","value":{"stringValue":`)
	put_string(w, text_of(&s.operation))
	put(w, `}},{"key":"component","value":{"stringValue":`)
	put_string(w, text_of(&s.component))
	put(w, `}},{"key":"count","value":{"stringValue":"`)
	put_uint(w, s.count)
	put(w, `"}},{"key":"duration_ms","value":{"stringValue":"`)
	put_uint(w, (s.end - s.start) / 1_000_000 if s.end > s.start else 0)
	put(w, `"}},{"key":"status","value":{"stringValue":`)
	put_string(w, s.status)
	put(w, `}}`)
	if s.error.n > 0 {
		put(w, `,{"key":"error.type","value":{"stringValue":`)
		put_string(w, text_of(&s.error))
		put(w, `}}`)
		put(w, `],"status":{"code":2}}`)
	} else {
		put(w, `],"status":{"code":0}}`)
	}
}

@(private)
put :: proc "contextless" (w: ^Writer, s: string) {
	if !w.ok {return}
	if len(s) > len(w.buf) - w.n {
		w.ok = false
		return
	}
	w.n += copy(w.buf[w.n:], s)
}

@(private)
put_uint :: proc "contextless" (w: ^Writer, value: u64) {
	digits: [20]u8
	put(w, decimal(digits[:], value))
}

@(private)
put_hex :: proc "contextless" (w: ^Writer, bytes: []u8) {
	hex := "0123456789abcdef"
	for b in bytes {
		pair := [2]u8{hex[b >> 4], hex[b & 15]}
		put(w, string(pair[:]))
	}
}

// A quoted JSON string. A byte that is not valid UTF-8 becomes U+FFFD.
@(private)
put_string :: proc "contextless" (w: ^Writer, s: string) {
	put(w, `"`)
	hex := "0123456789abcdef"
	for i := 0; i < len(s); {
		c := s[i]
		switch {
		case c == '"':
			put(w, `\"`)
		case c == '\\':
			put(w, `\\`)
		case c < 0x20:
			escape := [6]u8{'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]}
			put(w, string(escape[:]))
		case c < 0x80:
			put(w, s[i:i + 1])
		case:
			value, size := utf8.decode_rune_in_string(s[i:])
			if value == utf8.RUNE_ERROR && size <= 1 {
				put(w, "\uFFFD")
			} else {
				put(w, s[i:i + size])
				i += size
				continue
			}
		}
		i += 1
	}
	put(w, `"`)
}
