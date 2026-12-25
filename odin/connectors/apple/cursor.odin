// The position of the next page, bound to the operation, filters and window it
// was made for. It detects mistakes and is no secret (A7).
package connector_apple

import "core:crypto/sha2"
import "core:encoding/base64"
import "core:mem"
import "core:strconv"

@(private)
MAX_OFFSET :: 1_000_000_000

@(private = "file")
MAX_CURSOR :: 256

// The first 24 hexadecimal digits of the SHA-256 of the list and the position.
@(private = "file")
checksum :: proc(r: ^Request, position: string) -> (out: [24]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	add :: proc(ctx: ^sha2.Context_256, s: string) {
		sha2.update(ctx, transmute([]u8)s)
	}
	add(&ctx, "noko-apple-cursor\n")
	add(&ctx, position)
	add(&ctx, "\n")
	add(&ctx, COMMANDS[r.op].id)
	for value in ([6]Maybe(string){r.source, r.start, r.end, r.folder, r.query, r.mailbox}) {
		text, ok := value.?
		if !ok {
			add(&ctx, "\n-")
			continue
		}
		buf: [24]u8
		add(&ctx, "\n")
		add(&ctx, strconv.write_int(buf[:], i64(len(text)), 10))
		add(&ctx, ":")
		add(&ctx, text)
	}
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	hex := "0123456789abcdef"
	for i in 0 ..< 12 {
		out[2 * i] = hex[digest[i] >> 4]
		out[2 * i + 1] = hex[digest[i] & 15]
	}
	return
}

// `1:START:END:OFFSET` into buf.
@(private = "file")
position_text :: proc(buf: []u8, start, end: i64, offset: int) -> string {
	n := 0
	n += copy(buf[n:], "1:")
	num: [24]u8
	n += copy(buf[n:], strconv.write_int(num[:], start, 10))
	n += copy(buf[n:], ":")
	n += copy(buf[n:], strconv.write_int(num[:], end, 10))
	n += copy(buf[n:], ":")
	n += copy(buf[n:], strconv.write_int(num[:], i64(offset), 10))
	return string(buf[:n])
}

// The cursor of the page that starts at offset, allocated with allocator.
@(private)
cursor_write :: proc(r: ^Request, offset: int, allocator: mem.Allocator) -> (string, bool) {
	start, end: i64
	if r.op == .Calendar_Events {
		start = r.window[0].? or_else 0
		end = r.window[1].? or_else 0
	}
	buf: [128]u8
	position := position_text(buf[:], start, end, offset)
	check := checksum(r, position)
	n := len(position)
	n += copy(buf[n:], ":")
	n += copy(buf[n:], string(check[:]))
	text, err := base64.encode(buf[:n], base64.ENC_URL_TABLE, allocator, {.No_Padding})
	return text, err == nil
}

// A canonical decimal number of at most 15 digits, "-" allowed.
@(private = "file")
canonical :: proc(s: string) -> (value: i64, ok: bool) {
	digits := s
	negative := len(s) > 0 && s[0] == '-'
	if negative {digits = s[1:]}
	if len(digits) > 1 && digits[0] == '0' {return 0, false}
	value = decimal(digits, 15) or_return
	if negative && value == 0 {return 0, false}
	return -value if negative else value, true
}

// Takes the offset, and for events the window, from a cursor of this list.
@(private)
cursor_apply :: proc(r: ^Request, text: string) -> bool {
	if len(text) == 0 || len(text) > MAX_CURSOR {return false}
	decoded: [MAX_CURSOR]u8
	raw, err := base64.decode_into_buf(decoded[:], text, base64.DEC_URL_TABLE, {.Strict, .No_Padding})
	if err != nil {return false}
	parts: [5]string
	rest := string(raw)
	for i in 0 ..< 5 {
		at := -1
		for c, j in transmute([]u8)rest {
			if c == ':' {
				at = j
				break
			}
		}
		if i < 4 {
			if at < 0 {return false}
			parts[i], rest = rest[:at], rest[at + 1:]
		} else {
			if at >= 0 {return false}
			parts[i] = rest
		}
	}
	if parts[0] != "1" {return false}
	start := canonical(parts[1]) or_return
	end := canonical(parts[2]) or_return
	offset := canonical(parts[3]) or_return
	if offset < 1 || offset > MAX_OFFSET || start > end || end - start > MAX_RANGE_MS {return false}
	buf: [128]u8
	check := checksum(r, position_text(buf[:], start, end, int(offset)))
	same := parts[4] == string(check[:])
	when MUTANT == "cursor_unbound" {same = true}
	if !same {return false}
	r.offset = int(offset)
	if r.op == .Calendar_Events {r.window = {start, end}}
	return true
}
