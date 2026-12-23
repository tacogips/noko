package searchindex_engine

// Canonical manifest and head codecs. Both are plain text with one fixed shape.
// A decoded manifest is accepted only when re-encoding it reproduces the input
// bytes exactly, so there is no second spelling of any generation.

import "core:fmt"
import "core:mem"
import "core:strings"
import policy "../policy"

Inv :: struct {
	key: string, // owned by the manifest
	fp:  [32]u8, // exact content fingerprint of the prepared title and body
}

File_Ref :: struct {
	length: u64,
	sha:    [32]u8,
}

Manifest :: struct {
	allocator:  mem.Allocator,
	generation: u64,
	vector:     policy.Vector,
	identity:   string, // owned
	literal:    File_Ref,
	word:       File_Ref,
	inv:        []Inv, // owned, strictly increasing by binary key
}

manifest_release :: proc(m: ^Manifest) {
	for e in m.inv {
		if len(e.key) > 0 {delete(e.key, m.allocator)}
	}
	if len(m.inv) > 0 {delete(m.inv, m.allocator)}
	if len(m.identity) > 0 {delete(m.identity, m.allocator)}
	m^ = {}
}

MANIFEST_MAGIC :: "noko-search-index-manifest 1"
HEAD_MAGIC :: "noko-search-index-head 1"

@(private)
HEX := "0123456789abcdef"

@(private)
put_hex :: proc(b: ^strings.Builder, data: []u8) {
	for x in data {
		strings.write_byte(b, HEX[x >> 4])
		strings.write_byte(b, HEX[x & 15])
	}
}

@(private)
hex_value :: proc "contextless" (c: u8) -> (u8, bool) {
	switch {
	case c >= '0' && c <= '9': return c - '0', true
	case c >= 'a' && c <= 'f': return c - 'a' + 10, true
	}
	return 0, false
}

@(private)
unhex_fixed :: proc "contextless" (s: string, out: []u8) -> bool {
	if len(s) != 2 * len(out) {return false}
	for i in 0 ..< len(out) {
		hi, ok1 := hex_value(s[2 * i])
		lo, ok2 := hex_value(s[2 * i + 1])
		if !ok1 || !ok2 {return false}
		out[i] = hi << 4 | lo
	}
	return true
}

@(private)
unhex_alloc :: proc(s: string, allocator: mem.Allocator) -> (string, bool) {
	if len(s) % 2 != 0 {return "", false}
	if len(s) == 0 {return "", true}
	buf, err := make([]u8, len(s) / 2, allocator)
	if err != .None {return "", false}
	if !unhex_fixed(s, buf) {
		delete(buf, allocator)
		return "", false
	}
	return string(buf), true
}

@(private)
parse_dec :: proc "contextless" (s: string) -> (v: u64, ok: bool) {
	if len(s) == 0 || len(s) > 20 {return 0, false}
	if len(s) > 1 && s[0] == '0' {return 0, false}
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}

manifest_encode :: proc(m: ^Manifest, allocator: mem.Allocator) -> (out: []u8, ok: bool) {
	b := strings.builder_make(allocator)
	defer strings.builder_destroy(&b)
	fmt.sbprintf(&b, "%s\nformat %d\nanalyzer %s\ngeneration %d\nidentity ", MANIFEST_MAGIC, FORMAT, ANALYZER, m.generation)
	put_hex(&b, transmute([]u8)m.identity)
	fmt.sbprintf(&b, "\nprincipal %d\nepoch %d\n", m.vector.principal, m.vector.epoch)
	for i in 0 ..< policy.SOURCES {
		fmt.sbprintf(&b, "source %d %d %d ", i, int(m.vector.present[i]), m.vector.version[i])
		put_hex(&b, m.vector.image[i][:])
		strings.write_byte(&b, '\n')
	}
	fmt.sbprintf(&b, "literal %d ", m.literal.length)
	put_hex(&b, m.literal.sha[:])
	fmt.sbprintf(&b, "\nword %d ", m.word.length)
	put_hex(&b, m.word.sha[:])
	fmt.sbprintf(&b, "\ndocs %d\n", len(m.inv))
	for e in m.inv {
		fmt.sbprintf(&b, "doc ")
		put_hex(&b, transmute([]u8)e.key)
		strings.write_byte(&b, ' ')
		fp := e.fp
		put_hex(&b, fp[:])
		strings.write_byte(&b, '\n')
	}
	text := strings.to_string(b)
	if len(text) == 0 {return nil, false}
	buf, err := make([]u8, len(text), allocator)
	if err != .None {return nil, false}
	copy(buf, text)
	return buf, true
}

@(private)
next_line :: proc(data: string, pos: ^int) -> (line: string, ok: bool) {
	if pos^ >= len(data) {return "", false}
	end := pos^
	for end < len(data) && data[end] != '\n' {end += 1}
	if end >= len(data) {return "", false} // every line ends with a newline
	line = data[pos^:end]
	pos^ = end + 1
	return line, true
}

@(private)
fields :: proc(line: string, out: []string) -> int {
	n, i := 0, 0
	for i < len(line) {
		start := i
		for i < len(line) && line[i] != ' ' {i += 1}
		if n >= len(out) {return -1}
		out[n] = line[start:i]
		n += 1
		i += 1
	}
	return n
}

// Decode and require the exact canonical spelling.
manifest_decode :: proc(data: []u8, allocator: mem.Allocator) -> (m: Manifest, ok: bool) {
	text := string(data)
	pos := 0
	m.allocator = allocator
	failed := true
	defer if failed {manifest_release(&m)}
	f: [8]string
	line, lok := next_line(text, &pos)
	if !lok || line != MANIFEST_MAGIC {return}
	line, lok = next_line(text, &pos)
	if !lok || fields(line, f[:]) != 2 || f[0] != "format" || f[1] != "1" {return}
	line, lok = next_line(text, &pos)
	if !lok || fields(line, f[:]) != 2 || f[0] != "analyzer" || f[1] != ANALYZER {return}
	line, lok = next_line(text, &pos)
	if !lok || fields(line, f[:]) != 2 || f[0] != "generation" {return}
	m.generation, lok = parse_dec(f[1])
	if !lok {return}
	line, lok = next_line(text, &pos)
	n := fields(line, f[:])
	if !lok || (n != 2 && n != 1) || f[0] != "identity" {return}
	if n == 2 {
		m.identity, lok = unhex_alloc(f[1], allocator)
		if !lok {return}
	}
	line, lok = next_line(text, &pos)
	if !lok || fields(line, f[:]) != 2 || f[0] != "principal" {return}
	m.vector.principal, lok = parse_dec(f[1])
	if !lok {return}
	line, lok = next_line(text, &pos)
	if !lok || fields(line, f[:]) != 2 || f[0] != "epoch" {return}
	m.vector.epoch, lok = parse_dec(f[1])
	if !lok {return}
	for i in 0 ..< policy.SOURCES {
		line, lok = next_line(text, &pos)
		if !lok || fields(line, f[:]) != 5 || f[0] != "source" {return}
		idx, iok := parse_dec(f[1])
		pres, pok := parse_dec(f[2])
		ver, vok := parse_dec(f[3])
		if !iok || !pok || !vok || idx != u64(i) || pres > 1 {return}
		m.vector.present[i] = pres == 1
		m.vector.version[i] = ver
		if !unhex_fixed(f[4], m.vector.image[i][:]) {return}
	}
	line, lok = next_line(text, &pos)
	if !lok || fields(line, f[:]) != 3 || f[0] != "literal" {return}
	m.literal.length, lok = parse_dec(f[1])
	if !lok || !unhex_fixed(f[2], m.literal.sha[:]) {return}
	line, lok = next_line(text, &pos)
	if !lok || fields(line, f[:]) != 3 || f[0] != "word" {return}
	m.word.length, lok = parse_dec(f[1])
	if !lok || !unhex_fixed(f[2], m.word.sha[:]) {return}
	line, lok = next_line(text, &pos)
	if !lok || fields(line, f[:]) != 2 || f[0] != "docs" {return}
	count, cok := parse_dec(f[1])
	if !cok || count > MAX_DOCS {return}
	if count > 0 {
		inv, err := make([]Inv, int(count), allocator)
		if err != .None {return}
		m.inv = inv
	}
	for i in 0 ..< int(count) {
		line, lok = next_line(text, &pos)
		if !lok || fields(line, f[:]) != 3 || f[0] != "doc" {return}
		key, kok := unhex_alloc(f[1], allocator)
		if !kok {return}
		if len(key) == 0 || len(key) > MAX_KEY_BYTES {
			if len(key) > 0 {delete(key, allocator)}
			return
		}
		// Unfilled entries keep empty keys, which manifest_release skips.
		m.inv[i].key = key
		if !unhex_fixed(f[2], m.inv[i].fp[:]) || (i > 0 && !(m.inv[i - 1].key < key)) {return}
	}
	if pos != len(text) {return}
	again, eok := manifest_encode(&m, allocator)
	if !eok {return}
	defer delete(again, allocator)
	if len(again) != len(data) || mem.compare(again, data) != 0 {return}
	failed = false
	return m, true
}

Head_File :: struct {
	generation: u64,
	manifest:   [32]u8, // digest of the manifest bytes
}

head_encode :: proc(h: Head_File, allocator: mem.Allocator) -> (out: []u8, ok: bool) {
	b := strings.builder_make(allocator)
	defer strings.builder_destroy(&b)
	fmt.sbprintf(&b, "%s\ngeneration %d\nmanifest ", HEAD_MAGIC, h.generation)
	digest := h.manifest
	put_hex(&b, digest[:])
	strings.write_byte(&b, '\n')
	text := strings.to_string(b)
	buf, err := make([]u8, len(text), allocator)
	if err != .None {return nil, false}
	copy(buf, text)
	return buf, true
}

head_decode :: proc(data: []u8) -> (h: Head_File, ok: bool) {
	text := string(data)
	pos := 0
	f: [4]string
	line, lok := next_line(text, &pos)
	if !lok || line != HEAD_MAGIC {return}
	line, lok = next_line(text, &pos)
	if !lok || fields(line, f[:]) != 2 || f[0] != "generation" {return}
	h.generation, lok = parse_dec(f[1])
	if !lok || h.generation == 0 {return {}, false}
	line, lok = next_line(text, &pos)
	if !lok || fields(line, f[:]) != 2 || f[0] != "manifest" || !unhex_fixed(f[1], h.manifest[:]) {return {}, false}
	if pos != len(text) {return {}, false}
	return h, true
}
