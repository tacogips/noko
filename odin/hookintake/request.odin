package hookintake

// Raw HTTP request framing. The host reads bytes from one loopback peer and
// calls frame_read after each read. Nothing here touches a socket. Every
// length is checked before any allocation. Anything unusual is refused, never
// normalized. One accepted shape exists.

import policy "./policy"

ROUTE_LINE :: "POST /hooks/v1 HTTP/1.1"
SIGNATURE_VERSION :: "v1"
MAX_VERSION_LEN :: 8
MAX_B64_LEN :: 88

Frame_Config :: struct {
	authority:  string, // exact bound numeric host:port
	body_limit: int,
}

Frame_State :: enum u8 {
	Need_Head,
	Need_Body,
	Complete,
}

Frame :: struct {
	state:    Frame_State,
	head:     Head,
	head_len: int,
	total:    int,
}

frame_config_valid :: proc "contextless" (c: Frame_Config) -> bool {
	if c.body_limit < 1 || c.body_limit > policy.MAX_BODY_LIMIT {
		return false
	}
	if len(c.authority) < 9 || len(c.authority) > MAX_AUTHORITY {
		return false
	}
	colons := 0
	for i in 0 ..< len(c.authority) {
		ch := c.authority[i]
		if ch == ':' {
			colons += 1
		} else if ch != '.' && (ch < '0' || ch > '9') {
			return false
		}
	}
	return colons == 1
}

// Body bytes of a complete frame. The slice borrows `buf`.
frame_body :: proc(buf: []u8, f: Frame) -> []u8 {
	return buf[f.head_len:f.total]
}

// Examines the bytes read so far. Returns Need_Head or Need_Body until the
// exact request is present. Surplus bytes after the declared body are
// refused. After Complete the host must still treat a further readable byte
// as surplus before it answers.
frame_read :: proc(buf: []u8, cfg: Frame_Config) -> (f: Frame, err: Error) {
	if !frame_config_valid(cfg) {
		return {}, .Bad_Config
	}
	window := min(len(buf), policy.MAX_HEADER_BYTES)
	end := -1
	for i := 0; i + 4 <= window; i += 1 {
		if buf[i] == '\r' && buf[i + 1] == '\n' && buf[i + 2] == '\r' && buf[i + 3] == '\n' {
			end = i + 4
			break
		}
	}
	if end < 0 {
		if len(buf) >= policy.MAX_HEADER_BYTES {
			return {}, .Too_Large
		}
		return {state = .Need_Head}, .None
	}
	head, herr := parse_head(buf[:end], cfg)
	if herr != .None {
		return {}, herr
	}
	f.head = head
	f.head_len = end
	f.total = end + head.content_length
	switch {
	case len(buf) < f.total:
		f.state = .Need_Body
	case len(buf) == f.total:
		f.state = .Complete
	case:
		return {}, .Bad_Request
	}
	return f, .None
}

@(private)
is_tchar :: proc "contextless" (c: u8) -> bool {
	if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') {
		return true
	}
	switch c {
	case '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~':
		return true
	}
	return false
}

@(private)
lower :: proc "contextless" (c: u8) -> u8 {
	return c + 32 if c >= 'A' && c <= 'Z' else c
}

@(private)
eq_fold :: proc "contextless" (a: string, lower_b: string) -> bool {
	if len(a) != len(lower_b) {
		return false
	}
	for i in 0 ..< len(a) {
		if lower(a[i]) != lower_b[i] {
			return false
		}
	}
	return true
}

@(private)
trim_ows :: proc "contextless" (s: string) -> string {
	a, b := 0, len(s)
	for a < b && (s[a] == ' ' || s[a] == '\t') {
		a += 1
	}
	for b > a && (s[b - 1] == ' ' || s[b - 1] == '\t') {
		b -= 1
	}
	return s[a:b]
}

@(private)
valid_hook_id :: proc "contextless" (s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_HOOK_ID {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !ok {
			return false
		}
	}
	return true
}

@(private)
Seen :: enum u8 {
	Host,
	Content_Type,
	Content_Length,
	Stamp,
	Id,
	Signature,
}

// Parses one request head ending in CRLF CRLF. Strings in the result borrow
// `head`.
parse_head :: proc(head: []u8, cfg: Frame_Config) -> (h: Head, err: Error) {
	n := len(head)
	if n < 4 || n > policy.MAX_HEADER_BYTES {
		return {}, .Bad_Request
	}
	// Only CRLF line ends and plain printable text.
	for i in 0 ..< n {
		c := head[i]
		switch {
		case c == '\r':
			if i + 1 >= n || head[i + 1] != '\n' {
				return {}, .Bad_Request
			}
		case c == '\n':
			if i == 0 || head[i - 1] != '\r' {
				return {}, .Bad_Request
			}
		case c == '\t':
		case c < 0x20 || c >= 0x7f:
			return {}, .Bad_Request
		}
	}
	text := string(head)
	if text[n - 4:] != "\r\n\r\n" {
		return {}, .Bad_Request
	}
	pos := 0
	first := true
	seen: bit_set[Seen]
	for pos < n {
		stop := pos
		for text[stop] != '\r' {
			stop += 1
		}
		line := text[pos:stop]
		pos = stop + 2
		if first {
			if line != ROUTE_LINE {
				return {}, .Bad_Request
			}
			first = false
			continue
		}
		if len(line) == 0 {
			if pos != n {
				return {}, .Bad_Request
			}
			break
		}
		if line[0] == ' ' || line[0] == '\t' {
			return {}, .Bad_Request
		}
		colon := -1
		for i in 0 ..< len(line) {
			if line[i] == ':' {
				colon = i
				break
			}
			if !is_tchar(line[i]) {
				return {}, .Bad_Request
			}
		}
		if colon < 1 {
			return {}, .Bad_Request
		}
		name := line[:colon]
		value := trim_ows(line[colon + 1:])
		if e := head_field(&h, &seen, name, value, cfg); e != .None {
			return {}, e
		}
	}
	required := bit_set[Seen]{.Host, .Content_Type, .Content_Length, .Stamp, .Signature}
	if seen & required != required {
		if .Stamp not_in seen {
			return {}, .Bad_Timestamp
		}
		if .Signature not_in seen {
			return {}, .Bad_Signature_Header
		}
		return {}, .Bad_Request
	}
	return h, .None
}

@(private)
once :: proc(seen: ^bit_set[Seen], which: Seen) -> bool {
	if which in seen^ {
		return false
	}
	seen^ += {which}
	return true
}

@(private)
head_field :: proc(h: ^Head, seen: ^bit_set[Seen], name, value: string, cfg: Frame_Config) -> Error {
	switch {
	case eq_fold(name, "host"):
		if !once(seen, .Host) || value != cfg.authority {
			return .Bad_Request
		}
	case eq_fold(name, "content-type"):
		if !once(seen, .Content_Type) || !json_media_type(value) {
			return .Bad_Request
		}
	case eq_fold(name, "content-length"):
		if !once(seen, .Content_Length) {
			return .Bad_Request
		}
		return parse_length(h, value, cfg.body_limit)
	case eq_fold(name, "hook-timestamp"):
		if !once(seen, .Stamp) {
			return .Bad_Timestamp
		}
		v, ok := parse_decimal(value)
		if !ok {
			return .Bad_Timestamp
		}
		h.stamp = v
		h.stamp_text = value
	case eq_fold(name, "hook-id"):
		if !once(seen, .Id) {
			return .Bad_Id
		}
		h.id_present = true
		h.id_valid = valid_hook_id(value)
		h.id = value
	case eq_fold(name, "hook-signature"):
		if !once(seen, .Signature) {
			return .Bad_Signature_Header
		}
		return parse_signatures(h, value)
	case eq_fold(name, "transfer-encoding") || eq_fold(name, "content-encoding") || eq_fold(name, "expect") || eq_fold(name, "upgrade"):
		return .Bad_Request
	}
	return .None
}

@(private)
json_media_type :: proc "contextless" (v: string) -> bool {
	return eq_fold(v, "application/json") || eq_fold(v, "application/json; charset=utf-8")
}

@(private)
parse_length :: proc(h: ^Head, value: string, limit: int) -> Error {
	if len(value) < 1 || (len(value) > 1 && value[0] == '0') {
		return .Bad_Request
	}
	for i in 0 ..< len(value) {
		if value[i] < '0' || value[i] > '9' {
			return .Bad_Request
		}
	}
	if len(value) > 6 {
		return .Too_Large
	}
	v := 0
	for i in 0 ..< len(value) {
		v = v * 10 + int(value[i] - '0')
	}
	if v == 0 {
		return .Bad_Request
	}
	if v > limit {
		return .Too_Large
	}
	h.content_length = v
	return .None
}

// Up to eight space separated `version,base64` pairs. Every pair must be well
// framed. Each v1 pair must hold exactly one 32-byte tag. Other versions are
// framed and skipped. Without a v1 pair the request is unauthorized.
@(private)
parse_signatures :: proc(h: ^Head, value: string) -> Error {
	if len(value) == 0 {
		return .Bad_Signature_Header
	}
	rest := value
	count := 0
	for {
		count += 1
		if count > MAX_SIGNATURES {
			return .Bad_Signature_Header
		}
		sp := -1
		for i in 0 ..< len(rest) {
			if rest[i] == ' ' {
				sp = i
				break
			}
		}
		item := rest if sp < 0 else rest[:sp]
		comma := -1
		for i in 0 ..< len(item) {
			if item[i] == ',' {
				comma = i
				break
			}
		}
		if comma < 1 || comma > MAX_VERSION_LEN {
			return .Bad_Signature_Header
		}
		version := item[:comma]
		b64 := item[comma + 1:]
		for i in 0 ..< len(version) {
			c := version[i]
			if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) {
				return .Bad_Signature_Header
			}
		}
		if len(b64) > MAX_B64_LEN || !b64_shape_ok(transmute([]u8)b64) {
			return .Bad_Signature_Header
		}
		if version == SIGNATURE_VERSION {
			got, ok := b64_decode(transmute([]u8)b64, h.tags[h.tag_count][:])
			if !ok || got != TAG_LEN {
				return .Bad_Signature_Header
			}
			h.tag_count += 1
		}
		if sp < 0 {
			break
		}
		rest = rest[sp + 1:]
		if len(rest) == 0 {
			return .Bad_Signature_Header
		}
	}
	if h.tag_count == 0 {
		return .Unauthorized
	}
	return .None
}
