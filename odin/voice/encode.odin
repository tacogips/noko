package voice

// Output encodings: device inventory, canonical WAV, announcement lines and
// the retention selection. All are pure.

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

MAX_INVENTORY_BYTES :: 1048576
WAV_HEADER_BYTES :: 44
MAX_WAV_SAMPLES :: (int(max(u32)) - 36) / 2

@(private)
Device :: struct {
	uid, name:        strings.Builder,
	has_uid, has_name, has_default, is_default: bool,
}

json_quote :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"': strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case 8: strings.write_string(b, `\b`)
		case 12: strings.write_string(b, `\f`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case:
			if c < 0x20 {
				hex := "0123456789abcdef"
				strings.write_string(b, `\u00`)
				strings.write_byte(b, hex[c >> 4])
				strings.write_byte(b, hex[c & 15])
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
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
		key := strings.builder_from_bytes(key_store[:])
		json_string(j, &key) or_return
		name := strings.to_string(key)
		if j.pos - start > len(key_store) {name = ""}
		json_take(j, ':') or_return
		switch name {
		case "uid", "name":
			target := name == "uid" ? &d.uid : &d.name
			found := name == "uid" ? &d.has_uid : &d.has_name
			strings.builder_reset(target)
			if json_peek(j) == '"' {
				json_string(j, target) or_return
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
// the array is empty. The caller deletes the result.
render_inventory :: proc(data: []u8, allocator := context.allocator) -> (string, bool) {
	if len(data) > MAX_INVENTORY_BYTES || !utf8.valid_string(string(data)) {return "", false}
	out := strings.builder_make(allocator)
	d := Device{uid = strings.builder_make(allocator), name = strings.builder_make(allocator)}
	defer strings.builder_destroy(&d.uid)
	defer strings.builder_destroy(&d.name)
	ok := false
	defer if !ok {strings.builder_destroy(&out)}
	j := Json{text = string(data)}
	if !json_take(&j, '[') {return "", false}
	count := 0
	if !json_take(&j, ']') {
		for {
			d.has_uid, d.has_name, d.has_default = false, false, false
			if !read_device(&j, &d) || !d.has_uid || !d.has_name || !d.has_default {return "", false}
			strings.write_string(&out, d.is_default ? `{"isDefault":true,"name":` : `{"isDefault":false,"name":`)
			json_quote(&out, strings.to_string(d.name))
			strings.write_string(&out, `,"uid":`)
			json_quote(&out, strings.to_string(d.uid))
			strings.write_string(&out, "}\n")
			count += 1
			if json_take(&j, ']') {break}
			if !json_take(&j, ',') {return "", false}
		}
	}
	if !json_end(&j) {return "", false}
	if count == 0 {strings.write_byte(&out, '\n')}
	ok = true
	return strings.to_string(out), true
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
// a fraction part.
@(private)
write_decimal :: proc(b: ^strings.Builder, v: f64) {
	store: [64]u8
	text := ""
	for precision in 1 ..= 24 {
		text = fmt.bprintf(store[:], "%.*f", precision, v)
		back, ok := strconv.parse_f64(text)
		if ok && back == v {break}
	}
	strings.write_string(b, text)
}

// One announcement with sorted keys and a final newline. The caller deletes it.
render_line :: proc(samples: int, path: string, peak: f64, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"durationMs":`)
	strings.write_int(&b, samples / SAMPLES_PER_MS)
	strings.write_string(&b, `,"path":`)
	json_quote(&b, path)
	strings.write_string(&b, `,"peakDb":`)
	// Adding zero turns a negative zero into zero.
	write_decimal(&b, peak + 0)
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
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
