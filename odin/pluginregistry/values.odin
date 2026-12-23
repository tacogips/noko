// Field grammars of one registry record.
package pluginregistry

import "core:strings"
import "core:unicode/utf8"

Instant :: struct {
	seconds: i64,
	nanos:   u32,
}

before :: proc(a, b: Instant) -> bool {
	return a.seconds < b.seconds || (a.seconds == b.seconds && a.nanos < b.nanos)
}

@(private)
number :: proc(s: string) -> (v: int, ok: bool) {
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {return 0, false}
		v = v * 10 + int(s[i] - '0')
	}
	return v, len(s) > 0
}

@(private)
days_from_civil :: proc(y, m, d: int) -> i64 {
	year := y - (m <= 2 ? 1 : 0)
	era := (year >= 0 ? year : year - 399) / 400
	yoe := year - era * 400
	doy := (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return i64(era) * 146097 + i64(doe) - 719468
}

@(private)
civil_from_days :: proc(z: i64) -> (y, m, d: int) {
	days := z + 719468
	era := (days >= 0 ? days : days - 146096) / 146097
	doe := int(days - era * 146097)
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d = doy - (153 * mp + 2) / 5 + 1
	m = mp < 10 ? mp + 3 : mp - 9
	y = yoe + int(era) * 400 + (m <= 2 ? 1 : 0)
	return
}

// RFC 3339 with an offset. Leap seconds are refused.
parse_instant :: proc(s: string) -> (at: Instant, ok: bool) {
	if len(s) < 20 || len(s) > 40 {return}
	if s[4] != '-' || s[7] != '-' || (s[10] != 'T' && s[10] != 't') || s[13] != ':' || s[16] != ':' {return}
	y := number(s[0:4]) or_return
	m := number(s[5:7]) or_return
	d := number(s[8:10]) or_return
	hh := number(s[11:13]) or_return
	mm := number(s[14:16]) or_return
	ss := number(s[17:19]) or_return
	if m < 1 || m > 12 || hh > 23 || mm > 59 || ss > 59 {return}
	lengths := [12]int{31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31}
	last := lengths[m - 1]
	if m == 2 && y % 4 == 0 && (y % 100 != 0 || y % 400 == 0) {last = 29}
	if d < 1 || d > last {return}
	i := 19
	nanos := 0
	if s[i] == '.' {
		i += 1
		scale := 100_000_000
		count := 0
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			nanos += int(s[i] - '0') * scale
			scale /= 10
			i += 1
			count += 1
		}
		if count == 0 || count > 9 {return}
	}
	offset := 0
	if i >= len(s) {return}
	switch s[i] {
	case 'Z', 'z':
		i += 1
	case '+', '-':
		if len(s) - i != 6 || s[i + 3] != ':' {return}
		oh := number(s[i + 1:i + 3]) or_return
		om := number(s[i + 4:i + 6]) or_return
		if oh > 23 || om > 59 {return}
		offset = (oh * 60 + om) * 60 * (s[i] == '-' ? -1 : 1)
		i += 6
	case:
		return
	}
	if i != len(s) {return}
	at.seconds = days_from_civil(y, m, d) * 86400 + i64(hh * 3600 + mm * 60 + ss - offset)
	at.nanos = u32(nanos)
	return at, true
}

// The historical UTC spelling with zero, three, six or nine fraction digits.
@(private)
format_instant :: proc(at: Instant, buf: ^[40]u8) -> string {
	days := at.seconds / 86400
	rest := at.seconds % 86400
	if rest < 0 {
		rest += 86400
		days -= 1
	}
	y, m, d := civil_from_days(days)
	n := 0
	put_digits(buf, &n, y, 4)
	buf[n] = '-';n += 1
	put_digits(buf, &n, m, 2)
	buf[n] = '-';n += 1
	put_digits(buf, &n, d, 2)
	buf[n] = 'T';n += 1
	put_digits(buf, &n, int(rest / 3600), 2)
	buf[n] = ':';n += 1
	put_digits(buf, &n, int(rest / 60 % 60), 2)
	buf[n] = ':';n += 1
	put_digits(buf, &n, int(rest % 60), 2)
	if at.nanos != 0 {
		buf[n] = '.';n += 1
		if at.nanos % 1_000_000 == 0 {
			put_digits(buf, &n, int(at.nanos / 1_000_000), 3)
		} else if at.nanos % 1_000 == 0 {
			put_digits(buf, &n, int(at.nanos / 1_000), 6)
		} else {
			put_digits(buf, &n, int(at.nanos), 9)
		}
	}
	buf[n] = 'Z';n += 1
	return string(buf[:n])
}

@(private)
put_digits :: proc(buf: ^[40]u8, n: ^int, value, width: int) {
	v := value
	for i := width - 1; i >= 0; i -= 1 {
		buf[n^ + i] = u8('0' + v % 10)
		v /= 10
	}
	n^ += width
}

valid_digest :: proc(s: string) -> bool {
	if len(s) != 64 {return false}
	for i in 0 ..< len(s) {
		switch s[i] {
		case '0' ..= '9', 'a' ..= 'f':
		case:
			return false
		}
	}
	return true
}

// Absolute, not the root, no empty, dot or parent segments, no controls.
valid_path :: proc(p: string) -> bool {
	if len(p) < 2 || len(p) > MAX_PATH_BYTES || p[0] != '/' || !utf8.valid_string(p) {return false}
	for r in p {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {return false}
	}
	start := 1
	for i in 1 ..= len(p) {
		if i < len(p) && p[i] != '/' {continue}
		part := p[start:i]
		if part == "" || part == "." || part == ".." {return false}
		start = i + 1
	}
	return true
}

@(private)
hex_digit :: proc(c: u8) -> (int, bool) {
	switch c {
	case '0' ..= '9':
		return int(c - '0'), true
	case 'A' ..= 'F':
		return int(c - 'A') + 10, true
	}
	return 0, false
}

// Decode the path of a canonical file URL. Spellings the historical writer
// never produces are refused: raw reserved bytes, lowercase escapes, escaped
// separators and escaped unreserved characters.
@(private)
decode_file_url :: proc(url: string, out: ^[MAX_PATH_BYTES]u8) -> (path: string, ok: bool) {
	if !strings.has_prefix(url, "file:///") {return}
	s := url[len("file://"):]
	n := 0
	i := 0
	for i < len(s) {
		c := s[i]
		switch c {
		case 0x00 ..= 0x20, 0x7f ..= 0xff, '"', '#', '<', '>', '?', '`', '{', '}', '\\':
			return
		case '%':
			if len(s) - i < 3 {return}
			hi := hex_digit(s[i + 1]) or_return
			lo := hex_digit(s[i + 2]) or_return
			c = u8(hi * 16 + lo)
			switch c {
			case 0, '/', 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '.', '_', '~':
				return
			}
			i += 3
		case:
			i += 1
		}
		if n == len(out) {return}
		out[n] = c
		n += 1
	}
	path = string(out[:n])
	return path, valid_path(path)
}

// A file URL with a valid path, or a hierarchical URL with a host and no
// credentials. The URL is never dereferenced.
valid_source_uri :: proc(url: string) -> bool {
	if len(url) == 0 || len(url) > MAX_PATH_BYTES {return false}
	if strings.has_prefix(url, "file:") {
		buf: [MAX_PATH_BYTES]u8
		_, ok := decode_file_url(url, &buf)
		return ok
	}
	for i in 0 ..< len(url) {
		if url[i] <= 0x20 || url[i] >= 0x7f || url[i] == '\\' {return false}
	}
	colon := strings.index_byte(url, ':')
	if colon < 1 || url[0] < 'a' || url[0] > 'z' {return false}
	for i in 1 ..< colon {
		switch url[i] {
		case 'a' ..= 'z', '0' ..= '9', '+', '-', '.':
		case:
			return false
		}
	}
	if !strings.has_prefix(url[colon:], "://") {return false}
	authority := url[colon + 3:]
	for i in 0 ..< len(authority) {
		if authority[i] == '/' || authority[i] == '?' || authority[i] == '#' {
			authority = authority[:i]
			break
		}
	}
	return len(authority) > 0 && authority[0] != ':' && strings.index_byte(authority, '@') < 0
}
