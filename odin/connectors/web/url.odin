// Which addresses the reader asks for, and RFC 3986 reference resolution.
package connector_web

import "core:strings"
import "core:unicode/utf8"

@(private)
Join :: enum u8 {
	Ok,
	Refused,
	Too_Long,
}

@(private)
scheme_of :: proc "contextless" (s: string) -> (name_end: int) {
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z':
		case i > 0 && ((c >= '0' && c <= '9') || c == '+' || c == '-' || c == '.'):
		case c == ':' && i > 0:
			return i
		case:
			return -1
		}
	}
	return -1
}

@(private)
is_hex :: proc "contextless" (c: u8) -> bool {
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
}

@(private)
index_of_any :: proc "contextless" (s: string, a, b, c: u8) -> int {
	for i in 0 ..< len(s) {
		if s[i] == a || s[i] == b || s[i] == c {return i}
	}
	return len(s)
}

// The address the reader may request: https on port 443 and a DNS name. The
// fragment is removed. Allocated with allocator.
admit_url :: proc(raw: string, allocator := context.allocator) -> (string, Status) {
	if len(raw) > MAX_URL {return "", .Refused_Url}
	for i in 0 ..< len(raw) {
		if raw[i] < 0x21 || raw[i] == 0x7f || raw[i] == '\\' {return "", .Refused_Url}
	}
	colon := scheme_of(raw)
	if colon < 0 {return "", .Refused_Url}
	https := strings.equal_fold(raw[:colon], "https")
	if !https && !strings.equal_fold(raw[:colon], "http") {return "", .Refused_Url}
	rest := raw[colon + 1:]
	if !strings.has_prefix(rest, "//") {return "", .Refused_Url}
	rest = rest[2:]
	end := index_of_any(rest, '/', '?', '#')
	authority, tail := rest[:end], rest[end:]
	if len(authority) == 0 || strings.index_byte(authority, '@') >= 0 {return "", .Refused_Url}
	if authority[0] == '[' {return "", .Host_Refused}
	host := authority
	if at := strings.index_byte(authority, ':'); at >= 0 {
		host = authority[:at]
		port := authority[at + 1:]
		if port != (https ? "443" : "80") {return "", .Refused_Url}
	}
	if len(host) == 0 || len(host) > 253 {return "", .Refused_Url}
	// An IP literal: the last label is a number, as URL parsers read it.
	last := host[strings.last_index_byte(host, '.') + 1:]
	if len(last) > 0 {
		digits := 0
		for i in 0 ..< len(last) {
			if last[i] >= '0' && last[i] <= '9' {digits += 1}
		}
		hex := len(last) >= 2 && last[0] == '0' && (last[1] == 'x' || last[1] == 'X')
		if hex {
			for i in 2 ..< len(last) {
				if !is_hex(last[i]) {hex = false}
			}
		}
		if digits == len(last) || hex {return "", .Host_Refused}
	}
	label := 0
	for i in 0 ..= len(host) {
		if i == len(host) || host[i] == '.' {
			if label == 0 || label > 63 || host[i - 1] == '-' || host[i - label] == '-' {return "", .Refused_Url}
			label = 0
			continue
		}
		switch host[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-':
		case:
			return "", .Refused_Url
		}
		label += 1
	}

	if at := strings.index_byte(tail, '#'); at >= 0 {tail = tail[:at]}
	buf: [3 * MAX_URL + 16]u8 = ---
	w := Writer_Buf{data = buf[:]}
	put(&w, "https://")
	for i in 0 ..< len(host) {
		c := host[i]
		lower := [1]u8{c + 32 if c >= 'A' && c <= 'Z' else c}
		put(&w, string(lower[:]))
	}
	if len(tail) == 0 || tail[0] != '/' {put(&w, "/")}
	hex := "0123456789ABCDEF"
	for i in 0 ..< len(tail) {
		c := tail[i]
		switch {
		case c > 0x7e:
			escaped := [3]u8{'%', hex[c >> 4], hex[c & 15]}
			put(&w, string(escaped[:]))
		case c == '%' && !(i + 2 < len(tail) && is_hex(tail[i + 1]) && is_hex(tail[i + 2])):
			put(&w, "%25")
		case:
			put(&w, tail[i:i+1])
		}
	}
	if w.over {return "", .Refused_Url}
	out, err := strings.clone(string(buf[:w.n]), allocator)
	if err != nil {return "", .Memory}
	return out, .Ok
}

@(private)
Writer_Buf :: struct {
	data: []u8,
	n:    int,
	over: bool,
}

@(private)
put :: proc "contextless" (w: ^Writer_Buf, s: string) {
	if w.n + len(s) > len(w.data) {
		w.over = true
		return
	}
	w.n += copy(w.data[w.n:], s)
}

// RFC 3986 section 5.2.4, appending to w after the authority.
@(private)
put_path :: proc "contextless" (w: ^Writer_Buf, path: string) {
	root := w.n
	at := 0
	for at < len(path) {
		// path[at] is '/', or the start of a relative first segment.
		start := at
		if path[at] == '/' {at += 1}
		end := at
		for end < len(path) && path[end] != '/' {end += 1}
		segment := path[at:end]
		switch segment {
		case ".":
			if end == len(path) {put(w, "/")}
		case "..":
			for w.n > root {
				w.n -= 1
				if w.data[w.n] == '/' {break}
			}
			if end == len(path) {put(w, "/")}
		case:
			put(w, path[start:end])
		}
		at = end
	}
}

// Resolves ref against the absolute address base into out without allocating.
@(private)
join_into :: proc(out: []u8, base, ref: string) -> (string, Join) {
	// Browsers trim ASCII whitespace, drop tab and newline and encode spaces.
	trimmed := strings.trim(ref, " \t\r\n\f")
	clean: [MAX_URL + 1]u8 = ---
	c := Writer_Buf{data = clean[:]}
	for i := 0; i < len(trimmed); i += 1 {
		// W7 also holds for addresses.
		if trimmed[i] >= 0x80 {
			r, size := utf8.decode_rune_in_string(trimmed[i:])
			if !allowed_rune(r) {
				i += size - 1
				continue
			}
		}
		switch b := trimmed[i]; {
		case b == '\t' || b == '\n' || b == '\r':
		case b == ' ':
			put(&c, "%20")
		case b < 0x20 || b == 0x7f || b == '\\':
			return "", .Refused
		case:
			put(&c, trimmed[i:i + 1])
		}
		if c.over {return "", .Too_Long}
	}
	r := string(clean[:c.n])
	if at := strings.index_byte(r, '#'); at >= 0 {r = r[:at]}

	bcolon := scheme_of(base)
	if bcolon < 0 || !strings.has_prefix(base[bcolon + 1:], "//") {return "", .Refused}
	b_rest := base[bcolon + 3:]
	if at := strings.index_byte(b_rest, '#'); at >= 0 {b_rest = b_rest[:at]}
	b_end := index_of_any(b_rest, '/', '?', '?')
	b_authority, b_tail := b_rest[:b_end], b_rest[b_end:]
	b_query_at := strings.index_byte(b_tail, '?')
	b_path, b_query := b_tail, ""
	if b_query_at >= 0 {b_path, b_query = b_tail[:b_query_at], b_tail[b_query_at:]}

	scheme := base[:bcolon]
	authority, path, query := b_authority, "", ""
	own_authority := false
	if colon := scheme_of(r); colon >= 0 {
		scheme = r[:colon]
		if !strings.has_prefix(r[colon + 1:], "//") {return "", .Refused}
		r = r[colon + 1:]
		own_authority = true
	} else if strings.has_prefix(r, "//") {
		own_authority = true
	}
	https := strings.equal_fold(scheme, "https")
	if !https && !strings.equal_fold(scheme, "http") {return "", .Refused}

	merged: [2 * MAX_URL + 2]u8 = ---
	if own_authority {
		tail := r[2:]
		end := index_of_any(tail, '/', '?', '?')
		authority, tail = tail[:end], tail[end:]
		q := strings.index_byte(tail, '?')
		path = tail
		if q >= 0 {path, query = tail[:q], tail[q:]}
	} else {
		q := strings.index_byte(r, '?')
		rpath := r
		if q >= 0 {rpath, query = r[:q], r[q:]}
		switch {
		case len(rpath) == 0:
			path = b_path
			if q < 0 {query = b_query}
		case rpath[0] == '/':
			path = rpath
		case:
			m := Writer_Buf{data = merged[:]}
			if len(b_path) == 0 {
				put(&m, "/")
			} else {
				put(&m, b_path[:strings.last_index_byte(b_path, '/') + 1])
			}
			put(&m, rpath)
			if m.over {return "", .Too_Long}
			path = string(merged[:m.n])
		}
	}
	if len(authority) == 0 || strings.index_byte(authority, '@') >= 0 {return "", .Refused}

	w := Writer_Buf{data = out[:min(len(out), MAX_URL)]}
	put(&w, https ? "https://" : "http://")
	put(&w, authority)
	at := w.n
	put_path(&w, path)
	if w.n == at {put(&w, "/")}
	put(&w, query)
	if w.over {return "", .Too_Long}
	return string(out[:w.n]), .Ok
}

// An http or https address without user information and without a fragment.
join_url :: proc(base, ref: string, allocator := context.allocator) -> (string, bool) {
	buf: [MAX_URL]u8 = ---
	s, st := join_into(buf[:], base, ref)
	if st != .Ok {return "", false}
	out, err := strings.clone(s, allocator)
	return out, err == nil
}
