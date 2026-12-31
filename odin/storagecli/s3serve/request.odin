// The inbound filesystem mount accepts a deliberately small HTTP/1.1 subset.
package s3serve

import "core:mem"
import "core:strings"
import storage "../../storage"
import storagecli ".."
import sigv4 "../../../vendor/soko/odin/sigv4"

HEADER_MAX :: 16 << 10
FIELD_MAX :: 32

// Both results borrow s.
cut :: proc(s, separator: string) -> (string, string, bool) {
	at := strings.index(s, separator)
	if at < 0 {return s, "", false}
	return s[:at], s[at+len(separator):], true
}
CONNECTION_MAX :: 64

Field :: enum {
	Host,
	Authorization,
	Date,
	Hash,
	Length,
	Connection,
	Type,
}

Head :: struct {
	method: string,
	target: string,
	fields: [Field]string,
	present: bit_set[Field],
}

// Canonical unsigned decimal with no leading zeroes. Saturates at ceiling + 1
// while still checking every digit. Used only with small, fixed ceilings.
decimal :: proc(s: string, ceiling: int) -> (n: int, ok: bool) {
	if len(s) == 0 || (len(s) > 1 && s[0] == '0') {
		return 0, false
	}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {
			return 0, false
		}
		n = min(ceiling + 1, 10*n + int(c-'0'))
	}
	return n, true
}

field_of :: proc(name: string) -> (Field, bool) {
	for candidate, field in ([Field]string{
		.Host = "host", .Authorization = "authorization", .Date = "x-amz-date",
		.Hash = "x-amz-content-sha256", .Length = "content-length",
		.Connection = "connection", .Type = "content-type",
	}) {
		if sigv4.eq_fold(name, candidate) {
			return field, true
		}
	}
	return {}, false
}

visible :: proc(s: string) -> bool {
	for c in transmute([]u8)s {
		if c < ' ' || c > '~' {
			return false
		}
	}
	return true
}

// Borrows head bytes, including the exact target and header values. The
// caller supplies the complete CRLF CRLF terminated header without its body.
parse_head :: proc(raw, host: string) -> (head: Head, status: int) {
	line, rest, ok := cut(raw, "\r\n")
	if !ok || !visible(line) {
		return {}, 400
	}
	method, tail, sp := cut(line, " ")
	target, version, sp2 := cut(tail, " ")
	if !sp || !sp2 || version != "HTTP/1.1" || !strings.has_prefix(target, "/") ||
	   strings.contains_any(target, " #\\") {
		return {}, 400
	}
	head.method, head.target = method, target
	for n := 0; rest != "\r\n"; n += 1 {
		if n == FIELD_MAX {
			return {}, 400
		}
		line, rest, ok = cut(rest, "\r\n")
		name, value, colon := cut(line, ": ")
		field, known := field_of(name)
		if !ok || !colon || !known || field in head.present || len(value) == 0 ||
		   !visible(value) || value[0] == ' ' || value[len(value)-1] == ' ' {
			return {}, 400
		}
		head.present += {field}
		head.fields[field] = value
	}
	if .Connection in head.present && !sigv4.eq_fold(head.fields[.Connection], "close") {
		return {}, 400
	}
	required := bit_set[Field]{.Host, .Authorization, .Date, .Hash}
	if head.fields[.Host] != host || head.present & required != required {
		return {}, 403
	}
	if strings.contains(head.fields[.Type], "  ") {
		return {}, 400
	}
	return head, 0
}

// Decode exactly once into dst, then demand Soko's canonical spelling.
decode_value :: proc(s: string, dst: []u8, allocator: mem.Allocator) -> (string, int) {
	n := 0
	for i := 0; i < len(s); i += 1 {
		if n == len(dst) {
			return "", 400
		}
		c := s[i]
		if c == '%' {
			if len(s)-i < 3 {
				return "", 400
			}
			a, hi := sigv4.hex_value(s[i+1])
			b, lo := sigv4.hex_value(s[i+2])
			if !hi || !lo {
				return "", 400
			}
			c = a*16 + b
			i += 2
		}
		dst[n] = c
		n += 1
	}
	encoded, err := sigv4.encode_bytes(dst[:n], false, allocator)
	if err != .None {
		return "", 503
	}
	defer delete(encoded, allocator)
	if string(encoded) != s {
		return "", 400
	}
	return string(dst[:n]), 0
}

Query_Scratch :: struct {
	prefix: [storage.MAX_NAME]u8,
	cursor: [storage.CURSOR_MAX]u8,
}

Query_Field :: enum {Type, Prefix, Limit, Cursor}

parse_list :: proc(rf: ^storage.Request_Frame, query: string, scratch: ^Query_Scratch) -> int {
	seen: bit_set[Query_Field]
	rest := query
	for {
		pair, tail, more := cut(rest, "&")
		name, value, eq := cut(pair, "=")
		if !eq || len(value) == 0 {
			return 400
		}
		field: Query_Field
		switch name {
		case "list-type": field = .Type
		case "prefix": field = .Prefix
		case "max-keys": field = .Limit
		case "continuation-token": field = .Cursor
		case: return 400
		}
		if field in seen {
			return 400
		}
		seen += {field}
		switch field {
		case .Type:
			if value != "2" {
				return 400
			}
		case .Prefix, .Cursor:
			dst := scratch.prefix[:] if field == .Prefix else scratch.cursor[:]
			decoded, status := decode_value(value, dst, context.allocator)
			if status != 0 {
				return status
			}
			if field == .Prefix {
				rf.req.name = decoded
			} else {
				rf.cursor = decoded
			}
		case .Limit:
			limit, ok := decimal(value, storage.MAX_PAGE)
			if !ok || limit < 1 || limit > storage.MAX_PAGE {
				return 400
			}
			rf.req.limit = limit
		}
		if !more {break}
		rest = tail
	}
	required := bit_set[Query_Field]{.Type, .Prefix, .Limit}
	if seen & required != required {
		return 400
	}
	return 0
}

// Before any body allocation, bound the request and bind it to launcher authority.
// Returned names borrow the header or query scratch.
request_for :: proc(head: Head, gf: storage.Grant_Frame, scratch: ^Query_Scratch) -> (rf: storage.Request_Frame, status: int) {
	path, query, queried := cut(head.target[1:], "?")
	bucket, key, object := cut(path, "/")
	if !sigv4.valid_bucket(bucket) {
		return {}, 400
	}
	rf.req = {
		bucket = bucket, name = key, owner = gf.grant.owner, generation = gf.grant.generation,
	}
	if queried {
		if object || head.method != "GET" {
			return {}, 400
		}
		rf.req.verb = .List
		if st := parse_list(&rf, query, scratch); st != 0 {
			return {}, st
		}
	} else {
		if !object {
			return {}, 400
		}
		switch head.method {
		case "PUT": rf.req.verb = .Put
		case "GET": rf.req.verb = .Get
		case "HEAD": rf.req.verb = .Head
		case "DELETE": rf.req.verb = .Delete
		case: return {}, 400
		}
	}
	if .Length in head.present {
		n, ok := decimal(head.fields[.Length], storage.content_cap(gf.grant))
		if !ok || (rf.req.verb != .Put && n != 0) {
			return {}, 400
		}
		rf.req.length = n
	} else if rf.req.verb == .Put {
		return {}, 400
	}
	if !storage.valid_name(rf.req.name, rf.req.verb == .List) {
		return {}, 400
	}
	if d := storage.admit(gf.grant, rf.req); d != .Allow {
		return {}, http_status(storage.status_for(d))
	}
	if rf.cursor != "" {
		if _, ok := storage.cursor_open(storagecli.binding_for(gf, rf.req), rf.cursor); !ok {
			return {}, 400
		}
	}
	return rf, 0
}

http_status :: proc(st: storage.Status) -> int {
	#partial switch st {
	case .Invalid_Input: return 400
	case .Denied: return 403
	case .Not_Found: return 404
	case .Limit: return 413
	}
	return 503
}
