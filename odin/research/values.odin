package research

import wb "../workboard"

// Accepts any hyphenated UUID version and stores lower case text.
thread_ref_parse :: proc(text: string) -> (out: Thread_Ref, ok: bool) {
	if len(text) != REF_BYTES {return {}, false}
	for i in 0 ..< REF_BYTES {
		c := text[i]
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if c != '-' {return {}, false}
		} else if c >= 'A' && c <= 'F' {
			c += 32
		} else if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return {}, false
		}
		out.bytes[i] = c
	}
	return out, true
}

// UUIDv7 from a millisecond clock and caller supplied random bytes.
thread_ref_v7 :: proc(unix_ms: u64, random: [10]u8) -> (out: Thread_Ref) {
	raw: [16]u8
	for i in 0 ..< 6 {raw[i] = u8(unix_ms >> uint(40 - 8 * i))}
	r := random
	copy(raw[6:], r[:])
	raw[6] = 0x70 | (raw[6] & 0x0f)
	raw[8] = 0x80 | (raw[8] & 0x3f)
	digits := "0123456789abcdef"
	at := 0
	for b, i in raw {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			out.bytes[at] = '-'
			at += 1
		}
		out.bytes[at] = digits[b >> 4]
		out.bytes[at + 1] = digits[b & 0x0f]
		at += 2
	}
	return
}

// A bare slug gains the topic prefix exactly once.
topic_normalize :: proc(text: string) -> (Topic_ID, bool) {
	prefix := wb.TOPIC_PREFIX
	if len(text) >= len(prefix) && text[:len(prefix)] == prefix {
		return wb.topic_make(text)
	}
	if len(text) == 0 || len(text) > wb.MAX_TOPIC_SLUG {return {}, false}
	buf: [len(wb.TOPIC_PREFIX) + wb.MAX_TOPIC_SLUG]u8
	n := copy(buf[:], prefix)
	n += copy(buf[n:], text)
	return wb.topic_make(string(buf[:n]))
}

title_valid :: proc(title: string) -> bool {
	return wb.text_valid(title)
}

// "note:" or "item:" followed by exactly twenty zero padded digits.
DOC_KEY_BYTES :: 25

Doc_Key :: struct {
	bytes: [DOC_KEY_BYTES]u8,
}

Doc_Kind :: enum u8 {
	Note,
	Item,
}

doc_key_make :: proc(kind: Doc_Kind, id: u64) -> (k: Doc_Key) {
	copy(k.bytes[:], kind == .Note ? "note:" : "item:")
	v := id
	for i := DOC_KEY_BYTES - 1; i >= 5; i -= 1 {
		k.bytes[i] = u8('0' + v % 10)
		v /= 10
	}
	return
}

doc_key_parse :: proc(text: string) -> (kind: Doc_Kind, id: u64, ok: bool) {
	if len(text) != DOC_KEY_BYTES {return}
	switch text[:5] {
	case "note:": kind = .Note
	case "item:": kind = .Item
	case: return
	}
	for i in 5 ..< DOC_KEY_BYTES {
		c := text[i]
		if c < '0' || c > '9' {return kind, 0, false}
		d := u64(c - '0')
		if id > (max(u64) - d) / 10 {return kind, 0, false}
		id = id * 10 + d
	}
	return kind, id, id != 0
}

// "YYYY-MM-DDTHH:MM:SS.mmmZ" for a time at or after the Unix epoch.
RFC3339_BYTES :: 24

rfc3339 :: proc(unix_ms: i64, out: ^[RFC3339_BYTES]u8) -> string {
	ms := max(unix_ms, 0)
	days := ms / 86_400_000
	rest := ms % 86_400_000
	z := days + 719_468
	era := z / 146_097
	doe := z - era * 146_097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
	year := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	day := doy - (153 * mp + 2) / 5 + 1
	month := mp < 10 ? mp + 3 : mp - 9
	if month <= 2 {year += 1}
	put :: proc(out: ^[RFC3339_BYTES]u8, at, width: int, value: i64) {
		v := value
		for i := at + width - 1; i >= at; i -= 1 {
			out[i] = u8('0' + v % 10)
			v /= 10
		}
	}
	put(out, 0, 4, year)
	out[4] = '-'
	put(out, 5, 2, month)
	out[7] = '-'
	put(out, 8, 2, day)
	out[10] = 'T'
	put(out, 11, 2, rest / 3_600_000)
	out[13] = ':'
	put(out, 14, 2, rest / 60_000 % 60)
	out[16] = ':'
	put(out, 17, 2, rest / 1000 % 60)
	out[19] = '.'
	put(out, 20, 3, rest % 1000)
	out[23] = 'Z'
	return string(out[:])
}
