package voice

// Output encodings: device inventory, canonical WAV, announcement lines and
// the retention selection. All are pure.

import "core:fmt"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

MAX_INVENTORY_BYTES :: 1048576
WAV_HEADER_BYTES :: 44
MAX_WAV_SAMPLES :: (int(max(u32)) - 36) / 2

// A byte buffer that remembers a write it could not keep. Decoded values and
// every output are built in one, so a lost byte never passes for success.
@(private)
Text :: struct {
	bytes:  [dynamic]u8,
	failed: bool,
}

@(private)
text_make :: proc(allocator: mem.Allocator) -> Text {
	bytes, err := make([dynamic]u8, allocator)
	return Text{bytes = bytes, failed = err != nil}
}

// A buffer over fixed storage that never grows. Not to be destroyed.
@(private)
text_fixed :: proc(store: []u8) -> Text {
	return Text{bytes = mem.buffer_from_slice(store)}
}

@(private)
text_put :: proc(t: ^Text, s: string) {
	if t.failed {return}
	n, err := append(&t.bytes, ..transmute([]u8)s)
	if err != nil || n != len(s) {t.failed = true}
}

@(private)
text_byte :: proc(t: ^Text, c: u8) {
	store := [1]u8{c}
	text_put(t, string(store[:]))
}

@(private)
text_rune :: proc(t: ^Text, r: rune) {
	store, width := utf8.encode_rune(r)
	text_put(t, string(store[:width]))
}

@(private)
text_string :: proc(t: ^Text) -> string {
	return string(t.bytes[:])
}

@(private)
text_reset :: proc(t: ^Text) {
	clear(&t.bytes)
	t.failed = false
}

@(private)
text_destroy :: proc(t: ^Text) {
	delete(t.bytes)
}

// An exact copy that the caller owns, only of a buffer that kept every byte.
@(private)
text_copy :: proc(t: ^Text, allocator: mem.Allocator) -> (string, bool) {
	if t.failed {return "", false}
	out, err := make([]u8, len(t.bytes), allocator)
	if err != nil {return "", false}
	copy(out, t.bytes[:])
	return string(out), true
}

@(private)
Device :: struct {
	uid, name:        Text,
	has_uid, has_name, has_default, is_default: bool,
}

// Appends s as a JSON string to the caller's builder, which keeps ownership.
json_quote :: proc(b: ^strings.Builder, s: string) {
	// The buffer is borrowed for the call and handed back, grown or not.
	t := Text{bytes = b.buf}
	quote_into(&t, s)
	b.buf = t.bytes
}

@(private)
quote_into :: proc(t: ^Text, s: string) {
	text_byte(t, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"': text_put(t, `\"`)
		case '\\': text_put(t, `\\`)
		case 8: text_put(t, `\b`)
		case 12: text_put(t, `\f`)
		case '\n': text_put(t, `\n`)
		case '\r': text_put(t, `\r`)
		case '\t': text_put(t, `\t`)
		case:
			if c < 0x20 {
				hex := "0123456789abcdef"
				text_put(t, `\u00`)
				text_byte(t, hex[c >> 4])
				text_byte(t, hex[c & 15])
			} else {
				text_byte(t, c)
			}
		}
	}
	text_byte(t, '"')
}

@(private)
read_device :: proc(j: ^Json, d: ^Device) -> bool {
	json_take(j, '{') or_return
	if json_take(j, '}') {return false}
	key_store: [64]u8
	for {
		// Long unknown keys are truncated in the fixed store, so compare the source span.
		json_space(j)
		start := j.pos
		key := text_fixed(key_store[:])
		json_string(j, &key) or_return
		name := text_string(&key)
		if j.pos - start > len(key_store) {name = ""}
		json_take(j, ':') or_return
		switch name {
		case "uid", "name":
			target := name == "uid" ? &d.uid : &d.name
			found := name == "uid" ? &d.has_uid : &d.has_name
			text_reset(target)
			if json_peek(j) == '"' {
				json_string(j, target) or_return
				if target.failed {return false}
				found^ = true
			} else {
				json_skip(j, 2) or_return
				found^ = false
			}
		case "default":
			switch json_peek(j) {
			case 't':
				json_literal(j, "true") or_return
				d.has_default, d.is_default = true, true
			case 'f':
				json_literal(j, "false") or_return
				d.has_default, d.is_default = true, false
			case:
				json_skip(j, 2) or_return
				d.has_default = false
			}
		case:
			json_skip(j, 2) or_return
		}
		if json_take(j, '}') {return true}
		json_take(j, ',') or_return
	}
}

// Validates the whole inventory before returning any output. The result is one
// compact line per device in input order and ends with a newline even when
// the array is empty. It is returned only when every byte was kept; the caller
// deletes it.
render_inventory :: proc(data: []u8, allocator := context.allocator) -> (string, bool) {
	if len(data) > MAX_INVENTORY_BYTES || !utf8.valid_string(string(data)) {return "", false}
	out := text_make(allocator)
	defer text_destroy(&out)
	d := Device{uid = text_make(allocator), name = text_make(allocator)}
	defer text_destroy(&d.uid)
	defer text_destroy(&d.name)
	j := Json{text = string(data)}
	if !json_take(&j, '[') {return "", false}
	count := 0
	if !json_take(&j, ']') {
		for {
			d.has_uid, d.has_name, d.has_default = false, false, false
			if !read_device(&j, &d) || !d.has_uid || !d.has_name || !d.has_default {return "", false}
			text_put(&out, d.is_default ? `{"isDefault":true,"name":` : `{"isDefault":false,"name":`)
			quote_into(&out, text_string(&d.name))
			text_put(&out, `,"uid":`)
			quote_into(&out, text_string(&d.uid))
			text_put(&out, "}\n")
			count += 1
			if json_take(&j, ']') {break}
			if !json_take(&j, ',') {return "", false}
		}
	}
	if !json_end(&j) {return "", false}
	if count == 0 {text_byte(&out, '\n')}
	return text_copy(&out, allocator)
}

// The canonical 44 byte header of mono 16000 Hz signed 16 bit PCM.
wav_header :: proc(samples: int) -> (h: [WAV_HEADER_BYTES]u8, ok: bool) {
	if samples < 0 || samples > MAX_WAV_SAMPLES {return h, false}
	put32 :: proc(out: []u8, v: u32) {
		for k in 0 ..< 4 {out[k] = u8(v >> uint(8 * k))}
	}
	put16 :: proc(out: []u8, v: u16) {
		out[0], out[1] = u8(v), u8(v >> 8)
	}
	size := u32(samples) * 2
	copy(h[0:4], "RIFF")
	put32(h[4:8], size + 36)
	copy(h[8:16], "WAVEfmt ")
	put32(h[16:20], 16)
	put16(h[20:22], 1)
	put16(h[22:24], 1)
	put32(h[24:28], 16000)
	put32(h[28:32], 32000)
	put16(h[32:34], 2)
	put16(h[34:36], 16)
	copy(h[36:40], "data")
	put32(h[40:44], size)
	return h, true
}

// Little endian sample bytes. out must hold two bytes per sample.
pcm_bytes :: proc(pcm: []i16, out: []u8) {
	for s, i in pcm {
		u := u16(s)
		out[2 * i], out[2 * i + 1] = u8(u), u8(u >> 8)
	}
}

wav_bytes :: proc(pcm: []i16, allocator := context.allocator) -> ([]u8, bool) {
	h, ok := wav_header(len(pcm))
	if !ok {return nil, false}
	out, err := make([]u8, WAV_HEADER_BYTES + 2 * len(pcm), allocator)
	if err != nil {return nil, false}
	copy(out, h[:])
	pcm_bytes(pcm, out[WAV_HEADER_BYTES:])
	return out, true
}

peak_db :: proc(pcm: []i16) -> f64 {
	peak := i32(0)
	for s in pcm {peak = max(peak, abs(i32(s)))}
	if peak == 0 {return -120}
	return 20 * math.log10(f64(peak) / 32768)
}

// The shortest fixed decimal that reads back as the same value, always with
// a fraction part. False when no precision reads back.
@(private)
write_decimal :: proc(t: ^Text, v: f64) -> bool {
	store: [64]u8
	for precision in 1 ..= 24 {
		text := fmt.bprintf(store[:], "%.*f", precision, v)
		back, ok := strconv.parse_f64(text)
		if ok && back == v {
			text_put(t, text)
			return true
		}
	}
	return false
}

// One announcement with sorted keys and a final newline, or an empty string when
// it cannot be completed. The caller deletes it.
render_line :: proc(samples: int, path: string, peak: f64, allocator := context.allocator) -> string {
	line, _ := render_line_checked(samples, path, peak, allocator)
	return line
}

// The same announcement, telling a failure apart. Nothing is owned on false.
@(private)
render_line_checked :: proc(samples: int, path: string, peak: f64, allocator: mem.Allocator) -> (string, bool) {
	t := text_make(allocator)
	defer text_destroy(&t)
	duration: [32]u8
	text_put(&t, `{"durationMs":`)
	text_put(&t, fmt.bprintf(duration[:], "%d", samples / SAMPLES_PER_MS))
	text_put(&t, `,"path":`)
	quote_into(&t, path)
	text_put(&t, `,"peakDb":`)
	// Adding zero turns a negative zero into zero.
	if !write_decimal(&t, peak + 0) {return "", false}
	text_put(&t, "}\n")
	return text_copy(&t, allocator)
}

MAX_INBOX_FILES :: 1000

Retention :: struct {
	unlimited:  bool,
	max_age_ns: i128,
	max_count:  int,
}

retention_of :: proc(seconds: u64) -> Retention {
	if seconds == 0 {return Retention{unlimited = true, max_count = max(int)}}
	return Retention{max_age_ns = i128(seconds) * 1_000_000_000, max_count = MAX_INBOX_FILES}
}

Entry :: struct {
	name:     string,
	mtime_ns: i128,
	remove:   bool,
}

segment_name_ok :: proc(name: string) -> bool {
	if len(name) > 255 || !strings.has_prefix(name, "voice-") || !strings.has_suffix(name, ".wav") {return false}
	for i in 0 ..< len(name) {
		if name[i] == '/' || name[i] == 0 {return false}
	}
	return true
}

// Sorts by (mtime, name) and marks what to remove: every entry strictly older
// than the age limit, then the oldest of the rest beyond the count limit.
prune_select :: proc(entries: []Entry, now_ns: i128, r: Retention) {
	slice.sort_by(entries, proc(a, b: Entry) -> bool {
		if a.mtime_ns != b.mtime_ns {return a.mtime_ns < b.mtime_ns}
		return a.name < b.name
	})
	kept := 0
	for &e in entries {
		e.remove = !r.unlimited && now_ns - e.mtime_ns > r.max_age_ns
		if !e.remove {kept += 1}
	}
	excess := r.unlimited ? 0 : kept - r.max_count
	for &e in entries {
		if excess <= 0 {break}
		if !e.remove {
			e.remove = true
			excess -= 1
		}
	}
}
