package webhost

// Bounded HTTP/1 representation helpers shared by the listener and the probe.

import "core:strings"
import lw "../localweb"

@(private)
MAX_HEADERS :: 100
@(private)
CHUNK_OVERHEAD_MAX :: 8 * 1024

@(private)
Head :: struct {
	method, target, version: string,
	status:                  int, // responses only
	headers:                 [MAX_HEADERS]lw.Header,
	count:                   int,
	has_length, chunked:     bool,
	length:                  u64,
}

@(private)
Head_Error :: enum u8 {
	None,
	Invalid,
	Too_Many,
}

// Index just past the first CRLFCRLF, or -1.
@(private)
head_end :: proc(data: []u8) -> int {
	i := strings.index(string(data), "\r\n\r\n")
	if i < 0 {return -1}
	return i + 4
}

@(private)
is_token :: proc(s: string) -> bool {
	if len(s) == 0 {return false}
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9':
		case '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~':
		case: return false
		}
	}
	return true
}

// Decimal digits only. Values beyond u64 saturate so they stay over every cap.
@(private)
parse_length :: proc(s: string) -> (u64, bool) {
	if len(s) == 0 {return 0, false}
	value: u64 = 0
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {return 0, false}
		digit := u64(s[i] - '0')
		if value > (max(u64) - digit) / 10 {
			value = max(u64)
		} else {
			value = value * 10 + digit
		}
	}
	return value, true
}

// block ends with CRLFCRLF. Strings borrow block.
@(private)
parse_head :: proc(block: string, response: bool, head: ^Head) -> Head_Error {
	head^ = {}
	if len(block) < 4 {return .Invalid}
	rest := block[:len(block) - 2]
	first := true
	for len(rest) > 0 {
		end := strings.index(rest, "\r\n")
		if end < 0 {return .Invalid}
		line := rest[:end]
		rest = rest[end + 2:]
		for i in 0 ..< len(line) {
			if (line[i] < 0x20 && line[i] != '\t') || line[i] == 0x7f {return .Invalid}
		}
		if first {
			first = false
			one := strings.index(line, " ")
			if one <= 0 {return .Invalid}
			tail := line[one + 1:]
			if response {
				head.version = line[:one]
				if len(tail) < 3 {return .Invalid}
				code, code_ok := parse_length(tail[:3])
				if !code_ok || code < 100 || (len(tail) > 3 && tail[3] != ' ') {return .Invalid}
				head.status = int(code)
			} else {
				two := strings.index(tail, " ")
				if two <= 0 {return .Invalid}
				head.method = line[:one]
				head.target = tail[:two]
				head.version = tail[two + 1:]
				if !is_token(head.method) || strings.index(head.target, "\t") >= 0 {return .Invalid}
			}
			if head.version != "HTTP/1.1" && head.version != "HTTP/1.0" {return .Invalid}
			continue
		}
		colon := strings.index(line, ":")
		if colon <= 0 || !is_token(line[:colon]) {return .Invalid}
		if head.count == MAX_HEADERS {return .Too_Many}
		name := line[:colon]
		value := strings.trim(line[colon + 1:], " \t")
		head.headers[head.count] = {name, value}
		head.count += 1
		if lw.eq_fold(name, "content-length") {
			length, length_ok := parse_length(value)
			if !length_ok || (head.has_length && head.length != length) {return .Invalid}
			head.has_length, head.length = true, length
		} else if lw.eq_fold(name, "transfer-encoding") {
			if head.chunked || !lw.eq_fold(value, "chunked") || head.version != "HTTP/1.1" {return .Invalid}
			head.chunked = true
		}
	}
	if first || (head.chunked && head.has_length) {return .Invalid}
	return .None
}

@(private)
Chunk_State :: enum u8 {
	Size,
	Extension,
	Size_Lf,
	Data,
	Data_Cr,
	Data_Lf,
	Trailer_Start,
	Trailer,
	Trailer_Lf,
	Final_Lf,
	Done,
}

@(private)
Chunked :: struct {
	state:    Chunk_State,
	size:     u64, // remaining bytes of the current chunk
	total:    u64, // accepted body bytes
	digits:   int,
	overhead: int,
	surplus:  bool, // bytes followed the final chunk
}

@(private)
Body_Status :: enum u8 {
	More,
	Done,
	Invalid,
	Too_Large,
}

// Feed received bytes. Accepted bytes are copied into sink when it is not nil,
// and then sink must hold min(cap, c.total + len(data)) bytes.
@(private)
chunk_feed :: proc(c: ^Chunked, data: []u8, cap: u64, sink: []u8) -> Body_Status {
	i := 0
	for i < len(data) && c.state != .Done {
		b := data[i]
		switch c.state {
		case .Size:
			digit: int = -1
			switch b {
			case '0' ..= '9': digit = int(b - '0')
			case 'a' ..= 'f': digit = int(b - 'a') + 10
			case 'A' ..= 'F': digit = int(b - 'A') + 10
			}
			if digit >= 0 {
				if c.size > max(u64) / 16 {return .Too_Large}
				c.size = c.size * 16 + u64(digit)
				c.digits += 1
				if c.digits > 16 {return .Invalid}
			} else if c.digits > 0 && (b == ';' || b == ' ' || b == '\t') {
				c.state = .Extension
			} else if c.digits > 0 && b == '\r' {
				c.state = .Size_Lf
			} else {
				return .Invalid
			}
			i += 1
		case .Extension:
			if b == '\r' {
				c.state = .Size_Lf
			} else if b == '\n' {
				return .Invalid
			}
			c.overhead += 1
			i += 1
		case .Size_Lf:
			if b != '\n' {return .Invalid}
			i += 1
			if c.size == 0 {
				c.state = .Trailer_Start
			} else {
				if !lw.append_fits(c.total, c.size, cap) {return .Too_Large}
				c.state = .Data
			}
		case .Data:
			available := len(data) - i
			count := available if u64(available) < c.size else int(c.size)
			if sink != nil {
				copy(sink[int(c.total):], data[i:i + count])
			}
			c.total += u64(count)
			c.size -= u64(count)
			i += count
			if c.size == 0 {c.state = .Data_Cr}
		case .Data_Cr:
			if b != '\r' {return .Invalid}
			c.state = .Data_Lf
			i += 1
		case .Data_Lf:
			if b != '\n' {return .Invalid}
			c.state = .Size
			c.digits = 0
			i += 1
		case .Trailer_Start:
			c.state = .Final_Lf if b == '\r' else .Trailer
			c.overhead += 1
			i += 1
		case .Trailer:
			if b == '\r' {c.state = .Trailer_Lf}
			c.overhead += 1
			i += 1
		case .Trailer_Lf:
			if b != '\n' {return .Invalid}
			c.state = .Trailer_Start
			i += 1
		case .Final_Lf:
			if b != '\n' {return .Invalid}
			c.state = .Done
			i += 1
		case .Done:
		}
		if c.overhead > CHUNK_OVERHEAD_MAX {return .Invalid}
	}
	if c.state == .Done && i < len(data) {c.surplus = true}
	return .Done if c.state == .Done else .More
}

@(private)
status_text :: proc(status: int) -> string {
	switch status {
	case 200: return "OK"
	case 201: return "Created"
	case 202: return "Accepted"
	case 400: return "Bad Request"
	case 401: return "Unauthorized"
	case 403: return "Forbidden"
	case 404: return "Not Found"
	case 405: return "Method Not Allowed"
	case 408: return "Request Timeout"
	case 409: return "Conflict"
	case 410: return "Gone"
	case 413: return "Payload Too Large"
	case 415: return "Unsupported Media Type"
	case 422: return "Unprocessable Entity"
	case 429: return "Too Many Requests"
	case 431: return "Request Header Fields Too Large"
	case 503: return "Service Unavailable"
	}
	return "Internal Server Error"
}

// The whole response in buf. A HEAD reply keeps the length and drops the body.
@(private)
render_response :: proc(buf: []u8, reply: lw.Reply, head_only: bool, set_cookie := "") -> string {
	b := strings.builder_from_bytes(buf)
	strings.write_string(&b, "HTTP/1.1 ")
	strings.write_int(&b, reply.status)
	strings.write_byte(&b, ' ')
	strings.write_string(&b, status_text(reply.status))
	strings.write_string(&b, "\r\nContent-Type: application/json\r\nContent-Length: ")
	strings.write_int(&b, len(reply.body))
	strings.write_string(&b, "\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\n")
	if reply.no_store {
		strings.write_string(&b, "Cache-Control: no-store\r\n")
	}
	if set_cookie != "" {
		strings.write_string(&b, "Set-Cookie: ")
		strings.write_string(&b, set_cookie)
		strings.write_string(&b, "\r\n")
	}
	strings.write_string(&b, "\r\n")
	if !head_only {
		strings.write_string(&b, reply.body)
	}
	return strings.to_string(b)
}
