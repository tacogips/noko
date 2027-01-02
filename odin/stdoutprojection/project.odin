package stdoutprojection

import "core:mem"
import "core:strconv"
import "core:unicode/utf8"

@(private)
select_value :: proc(s: ^Tree, schema: Index, t: ^Tree, i: Index, depth: int) -> bool {
	if depth > 16 || !charge(t.work, 1) {return false}
	kind := type_of(s, member(s, schema, "type"))
	if !accepts_type(t, i, kind) {return false}
	#partial switch kind {
	case .Object:
		props := member(s, schema, "properties")
		if props == 0 {return false}
		link := &t.nodes[i].child
		for link^ != 0 {
			k := link^
			if !charge(t.work, 1) {return false}
			if sub := member(s, props, text_of(t, k)); sub != 0 &&
				select_value(s, sub, t, t.nodes[k].child, depth+1) {
				link = &t.nodes[k].next
			} else {
				if t.work.exhausted {return false}
				link^ = t.nodes[k].next
			}
		}
	case .Array:
		items := member(s, schema, "items")
		if items == 0 {return false}
		count := 0
		for v := t.nodes[i].child; v != 0; v = t.nodes[v].next {
			count += 1
			if count > 10000 || !select_value(s, items, t, v, depth+1) {return false}
		}
	case:
	}
	return validate_value(s, schema, t, i)
}

@(private)
Capture_Scratch :: struct {
	nodes: [MAX_CAPTURE_BYTES/2+2]Node,
	text: [MAX_CAPTURE_BYTES]u8,
}

@(private)
Projection_Scratch :: struct {
	schema: Schema_Scratch,
	original, masked: Capture_Scratch,
	raw: [MAX_CAPTURE_BYTES]u8,
	encoded: [MAX_RESULT_BYTES]u8,
	raw_marks, decoded_marks, new_marks: [MAX_CAPTURE_BYTES]bool,
}

// The destination is written only on success. Secrets are borrowed for this
// call. Allocation failure and work exhaustion remain infrastructure errors.
project :: proc(dst: []u8, schema, capture: string, secrets: []string, a: mem.Allocator) -> (int, Result) {
	if len(schema) > MAX_SOURCE_BYTES || len(capture) > MAX_CAPTURE_BYTES {return 0, .Too_Large}
	scratch, err := new(Projection_Scratch, a)
	if err != nil {return 0, .Resource}
	defer {
		mem.zero_explicit(scratch, size_of(Projection_Scratch))
		free(scratch, a)
	}
	work := Budget{remaining = 16_000_000}
	s := Tree{nodes = scratch.schema.nodes[:], text = scratch.schema.text[:], source = schema, work = &work}
	sc, sr, _ := read(&s, true)
	if sr != .Success {return 0, sr}
	if status, _ := check_root(&s, sc); status != .Success {return 0, status}

	t := Tree{nodes = scratch.original.nodes[:], text = scratch.original.text[:], source = capture, work = &work}
	root, status, _ := read(&t, false)
	if status != .Success {return 0, status}
	masked: Tree
	if len(secrets) != 0 {
		masked = {nodes = scratch.masked.nodes[:], text = scratch.masked.text[:], work = &work}
		if status = mask_capture(scratch, &t, &masked, secrets); status != .Success {return 0, status}
		t = masked
	}
	if !select_value(&s, sc, &t, root, 0) {
		return 0, .Resource if work.exhausted else .Invalid
	}
	w := Writer{dst = scratch.encoded[:], ok = true}
	emit(&w, &t, root)
	if !w.ok {return 0, .Too_Large}
	encoded := string(w.dst[:w.n])
	if mark_matches(scratch.raw_marks[:w.n], encoded, secrets, &work) {
		return 0, .Invalid
	}
	if work.exhausted {return 0, .Resource}
	if w.n > len(dst) {return 0, .Resource}
	return copy(dst, encoded), .Success
}

// Find all overlapping matches on the original bytes before replacement.
@(private)
mark_matches :: proc(marked: []bool, text: string, secrets: []string, work: ^Budget) -> bool {
	mem.zero_slice(marked)
	found := false
	for secret in secrets {
		if len(secret) == 0 || len(secret) > len(text) {continue}
		if !charge(work, len(text)) {return false}
		for i in 0 ..= len(text)-len(secret) {
			if text[i] != secret[0] {continue}
			if !charge(work, len(secret)) {return false}
			if text[i:i+len(secret)] != secret {continue}
			for j in i ..< i+len(secret) {marked[j] = true}
			found = true
		}
	}
	return found
}

@(private)
mask_capture :: proc(s: ^Projection_Scratch, original, masked: ^Tree, secrets: []string) -> Result {
	text := original.source
	raw_marks := s.raw_marks[:len(text)]
	raw := s.raw[:len(text)]
	copy(raw, text)
	mark_matches(raw_marks, text, secrets, original.work)
	if original.work.exhausted {return .Resource}
	// The raw mask may touch a string value only. Match key bytes before
	// any transformation, even when the key would later be discarded.
	for i in 1 ..< original.count {
		n := original.nodes[i]
		if n.kind != .String {continue}
		start := int(n.start)+1
		for k := start; k < len(text) && text[k] != '"'; k += 1 {
			if raw_marks[k] {raw[k], raw_marks[k] = '*', false}
			if text[k] == '\\' {
				k += 1
				if raw_marks[k] {raw[k], raw_marks[k] = '*', false}
			}
		}
	}
	for marked in raw_marks {if marked {return .Invalid}}
	masked.source = string(raw)
	_, status, _ := read(masked, false)
	if status != .Success {return status}
	if masked.count != original.count {return .Invalid}
	for i in 1 ..< original.count {
		n, m := original.nodes[i], masked.nodes[i]
		if n.start != m.start || n.kind != m.kind {return .Invalid}
		if n.kind != .Key && n.kind != .String {continue}
		old := text_of(original, Index(i))
		data := masked.text[m.text:m.text+m.size]
		old_marks, new_marks := s.decoded_marks[:len(old)], s.new_marks[:len(data)]
		had_secret := mark_matches(old_marks, old, secrets, original.work)
		has_secret := mark_matches(new_marks, string(data), secrets, original.work)
		if original.work.exhausted {return .Resource}
		if n.kind == .Key && (had_secret || has_secret) {return .Invalid}
		// An edit to an escape can change decoded positions. If the old
		// spelling also held a decoded secret, offsets are no longer safe.
		if had_secret {
			if len(old) != len(data) {return .Invalid}
			for j in 0 ..< len(data) {
				if old[j] != data[j] && data[j] != '*' {return .Invalid}
			}
		}
		for j in 0 ..< len(data) {
			if new_marks[j] || (had_secret && old_marks[j]) {data[j] = '*'}
		}
		if !utf8.valid_string(string(data)) ||
			mark_matches(new_marks, string(data), secrets, original.work) {return .Invalid}
		if original.work.exhausted {return .Resource}
	}
	return .Success
}

@(private)
Writer :: struct {dst: []u8, n: int, ok: bool}

@(private)
put :: proc(w: ^Writer, text: string) {
	if !w.ok || len(text) > len(w.dst)-w.n {
		w.ok = false
		return
	}
	w.n += copy(w.dst[w.n:], text)
}

@(private)
quote :: proc(w: ^Writer, text: string) {
	put(w, `"`)
	start := 0
	for i in 0 ..< len(text) {
		c := text[i]
		if c >= 32 && c != '"' && c != '\\' {continue}
		put(w, text[start:i])
		start = i+1
		switch c {
		case '"': put(w, `\"`)
		case '\\': put(w, `\\`)
		case '\b': put(w, `\b`)
		case '\t': put(w, `\t`)
		case '\n': put(w, `\n`)
		case '\f': put(w, `\f`)
		case '\r': put(w, `\r`)
		case:
			hex := "0123456789abcdef"
			escape := [6]u8{'\\','u','0','0',hex[c>>4],hex[c&15]}
			put(w, string(escape[:]))
		}
	}
	put(w, text[start:])
	put(w, `"`)
}

@(private)
put_number :: proc(w: ^Writer, written: string) {
	n := numeric(written)
	buffer: [32]u8
	if n.integral_token {
		if n.integer < 0 {put(w, strconv.write_int(buffer[:], i64(n.integer), 10))}
		else {put(w, strconv.write_uint(buffer[:], u64(n.integer), 10))}
		return
	}
	// Ryu's JSON display uses fixed notation from exponent -5 through 15
	// and preserves the floating representation for whole numbers.
	text, ok := strconv.write_float(buffer[:], n.float, 'e', -1, 64, {})
	if !ok {
		w.ok = false
		return
	}
	e := 0
	for e < len(text) && text[e] != 'e' {e += 1}
	if e == len(text) {w.ok = false; return}
	exponent, good := strconv.parse_int(text[e+1:], 10)
	if !good {
		w.ok = false
		return
	}
	if exponent >= -5 && exponent < 16 {
		fixed, fits := strconv.write_float(buffer[:], n.float, 'f', -1, 64, {})
		if !fits {
			w.ok = false
			return
		}
		put(w, fixed)
		for c in transmute([]u8)fixed {if c == '.' {return}}
		put(w, ".0")
	} else {
		put(w, text[:e+1])
		if exponent < 0 {put(w, "-")} else {put(w, "+")}
		put(w, strconv.write_int(buffer[:], i64(abs(exponent)), 10))
	}
}

@(private)
emit :: proc(w: ^Writer, t: ^Tree, i: Index) {
	if !w.ok {return}
	n := t.nodes[i]
	#partial switch n.kind {
	case .Object, .Array:
		object := n.kind == .Object
		put(w, "{" if object else "[")
		for c := n.child; c != 0 && w.ok; c = t.nodes[c].next {
			if c != n.child {put(w, ",")}
			if object {
				quote(w, text_of(t, c))
				put(w, ":")
				emit(w, t, t.nodes[c].child)
			} else {
				emit(w, t, c)
			}
		}
		put(w, "}" if object else "]")
	case .String: quote(w, text_of(t, i))
	case .Number: put_number(w, text_of(t, i))
	case .True: put(w, "true")
	case .False: put(w, "false")
	case .Null: put(w, "null")
	case: w.ok = false
	}
}
