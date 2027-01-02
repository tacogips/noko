package workerhost

import "core:crypto/sha2"
import "core:fmt"
import anydoc "../anydoc"
import placement "../placement"

// Pure parts of the offline worker host (docs/migration/noko-worker-placement.md).
// Input parsing, canonical dispatch bytes, frames and the classification result.
// Nothing here performs IO. Every buffer is a fixed array owned by the caller.

MAX_ITEMS :: placement.MAX_JOBS
MAX_NAME :: 64
MAX_HEAD :: 4096
MAX_STDIN :: 96 * 1024
MAX_FRAME :: 8192
MAX_RESULT :: 1024
CONTROLLER_MS :: 60000
LIMIT_CPU :: 10
LIMIT_NOFILE :: 32
LIMIT_FSIZE :: 65536
LIMIT_CORE :: 0
VERSION :: 1

Item :: struct {
	name:     [MAX_NAME]u8,
	name_len: int,
	head:     [MAX_HEAD]u8,
	head_len: int,
}

Items :: struct {
	n:    int,
	item: [MAX_ITEMS]Item,
}

// A request rejection with a stable reason. Rejections happen before any mutation.
Reject :: enum u8 {
	None,
	Json,
	Fields,
	Count,
	Name,
	Head,
	Size,
}

reject_text :: proc(r: Reject) -> string {
	switch r {
	case .None:   return ""
	case .Json:   return "input is not one closed JSON array"
	case .Fields: return "each item needs exactly name and head once"
	case .Count:  return "need 1 to 16 items"
	case .Name:   return "invalid name"
	case .Head:   return "head is not canonical base64 of at most 4096 bytes"
	case .Size:   return "input is larger than 98304 bytes"
	}
	return ""
}

valid_name :: proc(name: []u8) -> bool {
	if len(name) < 1 || len(name) > MAX_NAME {return false}
	if (len(name) == 1 && name[0] == '.') || (len(name) == 2 && name[0] == '.' && name[1] == '.') {return false}
	for c in name {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-'
		if !ok {return false}
	}
	return true
}

@(private)
b64_value :: proc(c: u8) -> int {
	switch {
	case c >= 'A' && c <= 'Z': return int(c - 'A')
	case c >= 'a' && c <= 'z': return int(c - 'a') + 26
	case c >= '0' && c <= '9': return int(c - '0') + 52
	case c == '+':             return 62
	case c == '/':             return 63
	}
	return -1
}

// Canonical base64 only. Padding is required, padding bits are zero.
decode_base64 :: proc(text: []u8, out: []u8) -> (int, bool) {
	if len(text) % 4 != 0 {return 0, false}
	n := 0
	for i := 0; i < len(text); i += 4 {
		last := i + 4 == len(text)
		v: [4]int
		pad := 0
		for k in 0 ..< 4 {
			c := text[i + k]
			if c == '=' {
				if !last || k < 2 {return 0, false}
				pad += 1
				v[k] = 0
				continue
			}
			if pad > 0 {return 0, false}
			v[k] = b64_value(c)
			if v[k] < 0 {return 0, false}
		}
		word := v[0] << 18 | v[1] << 12 | v[2] << 6 | v[3]
		produced := 3 - pad
		if n + produced > len(out) {return 0, false}
		if pad == 1 && word & 0xff != 0 {return 0, false}
		if pad == 2 && word & 0xffff != 0 {return 0, false}
		out[n] = u8(word >> 16)
		if produced > 1 {out[n + 1] = u8(word >> 8)}
		if produced > 2 {out[n + 2] = u8(word)}
		n += produced
	}
	return n, true
}

// A closed array of objects with exactly the keys name and head, each once and in
// either order. Strings carry no escapes. Anything else is a rejection.
parse_items :: proc(data: []u8, items: ^Items) -> Reject {
	if len(data) > MAX_STDIN {return .Size}
	items^ = {}
	p := 0
	skip :: proc(d: []u8, at: ^int) {
		for at^ < len(d) && (d[at^] == ' ' || d[at^] == '\n' || d[at^] == '\t' || d[at^] == '\r') {at^ += 1}
	}
	str :: proc(d: []u8, at: ^int) -> ([]u8, bool) {
		if at^ >= len(d) || d[at^] != '"' {return nil, false}
		at^ += 1
		start := at^
		for at^ < len(d) && d[at^] != '"' {
			if d[at^] == '\\' || d[at^] < 0x20 {return nil, false}
			at^ += 1
		}
		if at^ >= len(d) {return nil, false}
		s := d[start:at^]
		at^ += 1
		return s, true
	}
	skip(data, &p)
	if p >= len(data) || data[p] != '[' {return .Json}
	p += 1
	skip(data, &p)
	if p < len(data) && data[p] == ']' {return .Count}
	for {
		if items.n >= MAX_ITEMS {return .Count}
		skip(data, &p)
		if p >= len(data) || data[p] != '{' {return .Json}
		p += 1
		seen_name, seen_head := false, false
		it := &items.item[items.n]
		for {
			skip(data, &p)
			key, kok := str(data, &p)
			if !kok {return .Json}
			skip(data, &p)
			if p >= len(data) || data[p] != ':' {return .Json}
			p += 1
			skip(data, &p)
			val, vok := str(data, &p)
			if !vok {return .Json}
			switch string(key) {
			case "name":
				if seen_name {return .Fields}
				seen_name = true
				if !valid_name(val) {return .Name}
				copy(it.name[:], val)
				it.name_len = len(val)
			case "head":
				if seen_head {return .Fields}
				seen_head = true
				n, ok := decode_base64(val, it.head[:])
				if !ok {return .Head}
				it.head_len = n
			case:
				return .Fields
			}
			skip(data, &p)
			if p >= len(data) {return .Json}
			if data[p] == ',' {
				p += 1
				continue
			}
			if data[p] == '}' {
				p += 1
				break
			}
			return .Json
		}
		if !seen_name || !seen_head {return .Fields}
		items.n += 1
		skip(data, &p)
		if p >= len(data) {return .Json}
		if data[p] == ',' {
			p += 1
			continue
		}
		if data[p] == ']' {
			p += 1
			break
		}
		return .Json
	}
	skip(data, &p)
	if p != len(data) {return .Json}
	return .None
}

sha256 :: proc(data: []u8) -> placement.Digest {
	ctx: sha2.Context_256
	out: placement.Digest
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, out[:])
	return out
}

HEX := "0123456789abcdef"

hex_into :: proc(dst: []u8, src: []u8) {
	for b, i in src {
		dst[i * 2] = HEX[b >> 4]
		dst[i * 2 + 1] = HEX[b & 15]
	}
}

hex_digest :: proc(d: placement.Digest) -> [64]u8 {
	out: [64]u8
	digest := d
	hex_into(out[:], digest[:])
	return out
}

unhex :: proc(text: []u8, out: []u8) -> bool {
	if len(text) != len(out) * 2 {return false}
	for i in 0 ..< len(out) {
		hi, lo := nibble(text[i * 2]), nibble(text[i * 2 + 1])
		if hi < 0 || lo < 0 {return false}
		out[i] = u8(hi << 4 | lo)
	}
	return true
}

@(private)
nibble :: proc(c: u8) -> int {
	switch {
	case c >= '0' && c <= '9': return int(c - '0')
	case c >= 'a' && c <= 'f': return int(c - 'a') + 10
	}
	return -1
}

// The classification of one item and its canonical result bytes. The code is
// format in the high byte and failure in the low byte. A parse guarantee is never implied.
classify :: proc(name, head: []u8, buf: []u8) -> (text: []u8, code: u16) {
	f, fl := anydoc.detect(string(name), head)
	text = transmute([]u8)fmt.bprintf(buf, "format=%v failure=%v", f, fl)
	return text, u16(f) << 8 | u16(fl)
}

code_names :: proc(code: u16) -> (anydoc.Format, anydoc.Failure) {
	return anydoc.Format(code >> 8), anydoc.Failure(code & 0xff)
}

// The canonical dispatch. Every field of the binding, the immutable job and the
// policy is part of the bytes. Equal bytes are the same dispatch.
Dispatch :: struct {
	batch:    [32]u8,
	batch_len: int,
	b:        placement.Binding,
	name:     [MAX_NAME]u8,
	name_len: int,
	length:   int,
	sha:      placement.Digest,
	inc:      [8]u8, // fresh worker incarnation
	image:    placement.Digest,
}

encode_dispatch :: proc(d: ^Dispatch, buf: []u8) -> []u8 {
	inc: [16]u8
	hex_into(inc[:], d.inc[:])
	sha := hex_digest(d.sha)
	image := hex_digest(d.image)
	out := fmt.bprintf(
		buf,
		"D1 batch=%s idx=%d op=classify name=%s len=%d sha=%s slot=%d inc=%s epoch=%d attempt=%d gen=%d policy=native image=%s cpu=%d nofile=%d fsize=%d core=%d deadline=%d",
		string(d.batch[:d.batch_len]), d.b.idx, string(d.name[:d.name_len]), d.length, string(sha[:]), d.b.slot, string(inc[:]),
		d.b.epoch, d.b.attempt, d.b.gen, string(image[:]), LIMIT_CPU, LIMIT_NOFILE, LIMIT_FSIZE, LIMIT_CORE, d.b.deadline,
	)
	return transmute([]u8)out
}

// Splits "key=value" tokens in a fixed order. Returns false on any deviation.
@(private)
Tokens :: struct {
	text: string,
	pos:  int,
}

@(private)
next_pair :: proc(t: ^Tokens, key: string) -> (string, bool) {
	if t.pos >= len(t.text) {return "", false}
	start := t.pos
	for t.pos < len(t.text) && t.text[t.pos] != ' ' {t.pos += 1}
	tok := t.text[start:t.pos]
	if t.pos < len(t.text) {t.pos += 1}
	if len(tok) <= len(key) + 1 || tok[:len(key)] != key || tok[len(key)] != '=' {return "", false}
	return tok[len(key) + 1:], true
}

@(private)
number :: proc(s: string, max_value: u64) -> (u64, bool) {
	if len(s) == 0 || len(s) > 20 {return 0, false}
	v: u64
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, v <= max_value
}

// Parses and validates a dispatch against the fixed policy. A value outside the
// pinned limits or a policy other than native is a rejection.
decode_dispatch :: proc(data: []u8) -> (d: Dispatch, ok: bool) {
	t := Tokens{text = string(data)}
	head: string
	for t.pos < len(t.text) && t.text[t.pos] != ' ' {t.pos += 1}
	head = t.text[:t.pos]
	if t.pos < len(t.text) {t.pos += 1}
	if head != "D1" {return {}, false}
	v: string
	n: u64
	good: bool
	if v, good = next_pair(&t, "batch"); !good || len(v) < 1 || len(v) > len(d.batch) {return {}, false}
	copy(d.batch[:], v)
	d.batch_len = len(v)
	if v, good = next_pair(&t, "idx"); !good {return {}, false}
	if n, good = number(v, placement.MAX_JOBS - 1); !good {return {}, false}
	d.b.idx = u8(n)
	if v, good = next_pair(&t, "op"); !good || v != "classify" {return {}, false}
	if v, good = next_pair(&t, "name"); !good || !valid_name(transmute([]u8)v) {return {}, false}
	copy(d.name[:], v)
	d.name_len = len(v)
	if v, good = next_pair(&t, "len"); !good {return {}, false}
	if n, good = number(v, MAX_HEAD); !good {return {}, false}
	d.length = int(n)
	if v, good = next_pair(&t, "sha"); !good || !unhex(transmute([]u8)v, d.sha[:]) {return {}, false}
	if v, good = next_pair(&t, "slot"); !good {return {}, false}
	if n, good = number(v, placement.SLOTS - 1); !good {return {}, false}
	d.b.slot = u8(n)
	if v, good = next_pair(&t, "inc"); !good || !unhex(transmute([]u8)v, d.inc[:]) {return {}, false}
	if v, good = next_pair(&t, "epoch"); !good {return {}, false}
	if n, good = number(v, u64(max(u32))); !good {return {}, false}
	d.b.epoch = u32(n)
	if v, good = next_pair(&t, "attempt"); !good {return {}, false}
	if n, good = number(v, placement.MAX_ATTEMPTS); !good || n == 0 {return {}, false}
	d.b.attempt = u8(n)
	if v, good = next_pair(&t, "gen"); !good {return {}, false}
	if n, good = number(v, u64(max(u32))); !good || n == 0 {return {}, false}
	d.b.gen = u32(n)
	if v, good = next_pair(&t, "policy"); !good || v != "native" {return {}, false}
	if v, good = next_pair(&t, "image"); !good || !unhex(transmute([]u8)v, d.image[:]) {return {}, false}
	if v, good = next_pair(&t, "cpu"); !good || v != "10" {return {}, false}
	if v, good = next_pair(&t, "nofile"); !good || v != "32" {return {}, false}
	if v, good = next_pair(&t, "fsize"); !good || v != "65536" {return {}, false}
	if v, good = next_pair(&t, "core"); !good || v != "0" {return {}, false}
	if v, good = next_pair(&t, "deadline"); !good {return {}, false}
	if n, good = number(v, u64(max(i64))); !good {return {}, false}
	d.b.deadline = n
	if t.pos < len(t.text) {return {}, false}
	return d, true
}

// Staging directory names are generated from the binding, never from a job name.
attempt_dir :: proc(prefix: string, b: placement.Binding, buf: []u8) -> cstring {
	text := fmt.bprintf(buf[:len(buf) - 1], "%s-%d-%d", prefix, b.attempt, b.gen)
	buf[len(text)] = 0
	return cstring(raw_data(buf))
}

// Length-prefixed frames. The length is four big-endian bytes and at most MAX_FRAME.
Reader :: struct {
	fd: i32,
	n:  int,
	buf: [MAX_FRAME + 4]u8,
}

Read_Status :: enum u8 {
	More,
	Frame,
	Eof,
	Bad,
}

// Takes one complete frame out of the buffer and shifts the rest down.
reader_take :: proc(r: ^Reader, out: []u8) -> (int, Read_Status) {
	if r.n < 4 {return 0, .More}
	size := int(r.buf[0]) << 24 | int(r.buf[1]) << 16 | int(r.buf[2]) << 8 | int(r.buf[3])
	if size < 1 || size > MAX_FRAME || size > len(out) {return 0, .Bad}
	if r.n < 4 + size {return 0, .More}
	copy(out[:size], r.buf[4:4 + size])
	rest := r.n - 4 - size
	copy(r.buf[:rest], r.buf[4 + size:r.n])
	r.n = rest
	return size, .Frame
}

encode_frame :: proc(payload: []u8, out: []u8) -> int {
	if len(payload) < 1 || len(payload) > MAX_FRAME || len(out) < len(payload) + 4 {return 0}
	out[0] = u8(len(payload) >> 24)
	out[1] = u8(len(payload) >> 16)
	out[2] = u8(len(payload) >> 8)
	out[3] = u8(len(payload))
	copy(out[4:], payload)
	return len(payload) + 4
}
