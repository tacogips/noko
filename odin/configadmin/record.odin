package configadmin

// The canonical bounded extension record stored inside the settings file. It
// is a sequence of netstrings ("<length>:<bytes>") beginning with version 1.
// A record is admitted only if it decodes, validates and re-encodes to the same
// bytes. It contains no control bytes.

import "core:strings"
import "core:unicode/utf8"

MAX_RECORD_BYTES :: 3840
MAX_DIRECTORIES :: 128
MAX_INSTANCES :: 8
MAX_EVENTS :: 16
MAX_TEXT :: 256
MAX_PATH :: 1023
MAX_VARIABLES_BYTES :: 1024
MAX_DEPTH :: 8

Tri :: enum u8 {
	Unset,
	False,
	True,
}

Event :: struct {
	binding_id, source_id, kind, schedule: string,
	source_enabled, binding_enabled:       Tri,
	mapped:                                bool, // inputMapping mode event-input
	mirror:                                Tri,
}

Instance :: struct {
	identity, workflow, source_identity: string,
	workdir, variables:                  string,
	events:                              [MAX_EVENTS]Event,
	event_count:                         int,
}

Record :: struct {
	assistance, vendor, model: string,
	port:                      u16, // 0 means unset
	enabled:                   Tri,
	storage:                   string, // empty means the profile default
	directories:               [MAX_DIRECTORIES]string, // sorted, unique
	directory_count:           int,
	instances:                 [MAX_INSTANCES]Instance,
	instance_count:            int,
}

// Valid UTF-8 without C0, DEL or C1 controls, at most limit bytes.
@(private)
clean :: proc(s: string, limit: int) -> bool {
	if len(s) > limit || !utf8.valid_string(s) {return false}
	for r in s {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {return false}
	}
	return true
}

valid_text :: proc(s: string) -> bool {
	return len(s) > 0 && clean(s, MAX_TEXT)
}

valid_id :: proc(s: string) -> bool {
	return valid_text(s) && strings.trim_space(s) == s
}

// Absolute canonical spelling: no empty, dot or dot-dot component, not "/".
valid_path :: proc(s: string) -> bool {
	if len(s) < 2 || s[0] != '/' || s[len(s) - 1] == '/' || !clean(s, MAX_PATH) {return false}
	start := 1
	for i in 1 ..= len(s) {
		if i < len(s) && s[i] != '/' {continue}
		part := s[start:i]
		if len(part) == 0 || len(part) > 127 || part == "." || part == ".." {return false}
		start = i + 1
	}
	return true
}

// A bounded JSON object. The host builds it from coerced values and rejects
// duplicate keys there. This checks shape and depth again for stored data.
valid_variables :: proc(s: string) -> bool {
	if len(s) < 2 || s[0] != '{' || !clean(s, MAX_VARIABLES_BYTES) {return false}
	pos := 0
	return scan_value(s, &pos, 1) && pos == len(s)
}

@(private)
scan_value :: proc(s: string, pos: ^int, depth: int) -> bool {
	if pos^ >= len(s) {return false}
	switch s[pos^] {
	case '{', '[':
		if depth > MAX_DEPTH {return false}
		object := s[pos^] == '{'
		close: u8 = '}' if object else ']'
		pos^ += 1
		if pos^ < len(s) && s[pos^] == close {
			pos^ += 1
			return true
		}
		for {
			if object {
				if !scan_string(s, pos) || pos^ >= len(s) || s[pos^] != ':' {return false}
				pos^ += 1
			}
			if !scan_value(s, pos, depth + 1) || pos^ >= len(s) {return false}
			if s[pos^] == close {
				pos^ += 1
				return true
			}
			if s[pos^] != ',' {return false}
			pos^ += 1
		}
	case '"':
		return scan_string(s, pos)
	}
	for word in ([]string{"true", "false", "null"}) {
		if strings.has_prefix(s[pos^:], word) {
			pos^ += len(word)
			return true
		}
	}
	digits := 0
	for pos^ < len(s) && strings.index_byte("0123456789+-.eE", s[pos^]) >= 0 {
		if s[pos^] >= '0' && s[pos^] <= '9' {digits += 1}
		pos^ += 1
	}
	return digits > 0
}

@(private)
scan_string :: proc(s: string, pos: ^int) -> bool {
	if pos^ >= len(s) || s[pos^] != '"' {return false}
	pos^ += 1
	for pos^ < len(s) {
		c := s[pos^]
		pos^ += 1
		if c == '"' {return true}
		if c == '\\' {pos^ += 1}
	}
	return false
}

valid_event :: proc(e: ^Event) -> bool {
	if !valid_id(e.binding_id) || !valid_id(e.source_id) || e.kind != "cron" {return false}
	if !valid_text(e.schedule) || strings.trim_space(e.schedule) == "" {return false}
	return e.mapped || e.mirror == .Unset
}

record_valid :: proc(rec: ^Record) -> bool {
	if rec.assistance != "" && !valid_text(rec.assistance) {return false}
	if (rec.vendor != "" || rec.model != "") && !valid_choice_syntax(rec.vendor, rec.model) {return false}
	if rec.storage != "" && !valid_path(rec.storage) {return false}
	if rec.directory_count < 0 || rec.directory_count > MAX_DIRECTORIES {return false}
	for i in 0 ..< rec.directory_count {
		if !valid_path(rec.directories[i]) {return false}
		if i > 0 && rec.directories[i - 1] >= rec.directories[i] {return false}
	}
	if rec.instance_count < 0 || rec.instance_count > MAX_INSTANCES {return false}
	for i in 0 ..< rec.instance_count {
		inst := &rec.instances[i]
		if !valid_id(inst.identity) || !valid_id(inst.workflow) || !valid_id(inst.source_identity) {return false}
		if inst.workdir != "" && !valid_path(inst.workdir) {return false}
		if inst.variables != "" && !valid_variables(inst.variables) {return false}
		for k in 0 ..< i {
			if rec.instances[k].identity == inst.identity {return false}
		}
		if inst.event_count < 0 || inst.event_count > MAX_EVENTS {return false}
		for j in 0 ..< inst.event_count {
			event := &inst.events[j]
			if !valid_event(event) {return false}
			for k in 0 ..< j {
				other := &inst.events[k]
				if other.binding_id == event.binding_id {return false}
				if other.source_id == event.source_id &&
				   (other.kind != event.kind || other.schedule != event.schedule || other.source_enabled != event.source_enabled) {
					return false
				}
			}
		}
	}
	return true
}

@(private)
Writer :: struct {
	buf:  []u8,
	n:    int,
	full: bool,
}

@(private)
decimal :: proc(dst: ^[20]u8, v: int) -> string {
	n := 20
	x := v
	for {
		n -= 1
		dst[n] = u8('0' + x % 10)
		x /= 10
		if x == 0 {break}
	}
	return string(dst[n:])
}

@(private)
put :: proc(w: ^Writer, s: string) {
	digits: [20]u8
	length := decimal(&digits, len(s))
	if w.full || w.n + len(length) + 1 + len(s) > len(w.buf) {
		w.full = true
		return
	}
	w.n += copy(w.buf[w.n:], length)
	w.buf[w.n] = ':'
	w.n += 1
	w.n += copy(w.buf[w.n:], s)
}

@(private)
put_number :: proc(w: ^Writer, v: int) {
	digits: [20]u8
	put(w, decimal(&digits, v))
}

@(private)
tri_text :: proc(t: Tri) -> string {
	switch t {
	case .Unset: return ""
	case .False: return "0"
	case .True: return "1"
	}
	return ""
}

// Encode into dst. False when the candidate does not fit; nothing is truncated
// into an admitted record.
encode :: proc(rec: ^Record, dst: []u8) -> (n: int, ok: bool) {
	w := Writer{buf = dst[:min(len(dst), MAX_RECORD_BYTES)]}
	put(&w, "1")
	put(&w, rec.assistance)
	put(&w, rec.vendor)
	put(&w, rec.model)
	if rec.port == 0 {put(&w, "")} else {put_number(&w, int(rec.port))}
	put(&w, tri_text(rec.enabled))
	put(&w, rec.storage)
	put_number(&w, rec.directory_count)
	for i in 0 ..< rec.directory_count {put(&w, rec.directories[i])}
	put_number(&w, rec.instance_count)
	for i in 0 ..< rec.instance_count {
		inst := &rec.instances[i]
		put(&w, inst.identity)
		put(&w, inst.workflow)
		put(&w, inst.source_identity)
		put(&w, inst.workdir)
		put(&w, inst.variables)
		put_number(&w, inst.event_count)
		for j in 0 ..< inst.event_count {
			e := &inst.events[j]
			put(&w, e.binding_id)
			put(&w, e.source_id)
			put(&w, e.kind)
			put(&w, e.schedule)
			put(&w, tri_text(e.source_enabled))
			put(&w, tri_text(e.binding_enabled))
			put(&w, "1" if e.mapped else "")
			put(&w, tri_text(e.mirror))
		}
	}
	if w.full {return 0, false}
	return w.n, true
}

@(private)
Reader :: struct {
	data: string,
	pos:  int,
	bad:  bool,
}

@(private)
take :: proc(r: ^Reader) -> string {
	length, digits := 0, 0
	for !r.bad && r.pos < len(r.data) && r.data[r.pos] >= '0' && r.data[r.pos] <= '9' {
		length = length * 10 + int(r.data[r.pos] - '0')
		digits += 1
		r.pos += 1
		if length > MAX_RECORD_BYTES {r.bad = true}
	}
	if r.bad || digits == 0 || r.pos >= len(r.data) || r.data[r.pos] != ':' || length > len(r.data) - r.pos - 1 {
		r.bad = true
		return ""
	}
	r.pos += 1
	out := r.data[r.pos:r.pos + length]
	r.pos += length
	return out
}

@(private)
take_number :: proc(r: ^Reader, limit: int) -> int {
	s := take(r)
	v := 0
	if len(s) == 0 || len(s) > 5 {r.bad = true}
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			r.bad = true
			break
		}
		v = v * 10 + int(s[i] - '0')
	}
	if v > limit {r.bad = true}
	return 0 if r.bad else v
}

@(private)
take_tri :: proc(r: ^Reader) -> Tri {
	switch take(r) {
	case "": return .Unset
	case "0": return .False
	case "1": return .True
	}
	r.bad = true
	return .Unset
}

// Strict decoding. Strings in rec borrow data. An empty input is the empty
// record. On failure rec is left empty.
decode :: proc(data: string, rec: ^Record) -> bool {
	rec^ = {}
	if data == "" {return true}
	if len(data) > MAX_RECORD_BYTES {return false}
	r := Reader{data = data}
	if take(&r) != "1" {return false}
	rec.assistance = take(&r)
	rec.vendor = take(&r)
	rec.model = take(&r)
	if port := take(&r); port != "" {
		v := 0
		for i in 0 ..< len(port) {
			if port[i] < '0' || port[i] > '9' || v > 65535 {
				r.bad = true
				break
			}
			v = v * 10 + int(port[i] - '0')
		}
		if v < 1 || v > 65535 {r.bad = true} else {rec.port = u16(v)}
	}
	rec.enabled = take_tri(&r)
	rec.storage = take(&r)
	rec.directory_count = take_number(&r, MAX_DIRECTORIES)
	for i in 0 ..< rec.directory_count {rec.directories[i] = take(&r)}
	rec.instance_count = take_number(&r, MAX_INSTANCES)
	for i in 0 ..< rec.instance_count {
		inst := &rec.instances[i]
		inst.identity = take(&r)
		inst.workflow = take(&r)
		inst.source_identity = take(&r)
		inst.workdir = take(&r)
		inst.variables = take(&r)
		inst.event_count = take_number(&r, MAX_EVENTS)
		for j in 0 ..< inst.event_count {
			e := &inst.events[j]
			e.binding_id = take(&r)
			e.source_id = take(&r)
			e.kind = take(&r)
			e.schedule = take(&r)
			e.source_enabled = take_tri(&r)
			e.binding_enabled = take_tri(&r)
			e.mapped = take_tri(&r) == .True
			e.mirror = take_tri(&r)
		}
	}
	again: [MAX_RECORD_BYTES]u8
	n, fits := 0, false
	if !r.bad && r.pos == len(r.data) && record_valid(rec) {n, fits = encode(rec, again[:])}
	if !fits || string(again[:n]) != data {
		rec^ = {}
		return false
	}
	return true
}

// Admission of a stored record image.
record_ok :: proc(data: string) -> bool {
	rec: Record
	return data != "" && decode(data, &rec)
}
