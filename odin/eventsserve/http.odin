package eventsserve

// Request head admission for the single request loopback listener. Every
// refusal happens before a body is read, and none of them counts an event.

import "core:crypto"
import "core:strings"

MAX_HEAD_BYTES :: 8192
MAX_GRAPHQL_BYTES :: 65536

Route :: enum u8 {
	Health,
	Emit,
	Graphql,
}

Head :: struct {
	method, target:                                   string,
	host, content_type, authorization, origin:        string,
	content_length:                                   int,
	has_host, has_type, has_auth, has_origin, has_length: bool,
}

// head is everything before the blank line.
parse_head :: proc(head: string) -> (h: Head, ok: bool) {
	rest := head
	line := strings.split_iterator(&rest, "\r\n") or_return
	first := strings.index_byte(line, ' ')
	last := strings.last_index_byte(line, ' ')
	if first <= 0 || last <= first + 1 || line[last + 1:] != "HTTP/1.1" {
		return {}, false
	}
	h.method, h.target = line[:first], line[first + 1:last]
	if strings.index_byte(h.target, ' ') >= 0 {
		return {}, false
	}
	for field in strings.split_iterator(&rest, "\r\n") {
		colon := strings.index_byte(field, ':')
		if colon <= 0 || strings.index_byte(field[:colon], ' ') >= 0 {
			return {}, false
		}
		name, value := field[:colon], strings.trim(field[colon + 1:], " \t")
		seen: ^bool
		switch {
		case strings.equal_fold(name, "Transfer-Encoding"), strings.equal_fold(name, "Content-Encoding"),
		     strings.equal_fold(name, "Expect"), strings.equal_fold(name, "Upgrade"):
			return {}, false
		case strings.equal_fold(name, "Host"):
			seen, h.host = &h.has_host, value
		case strings.equal_fold(name, "Content-Type"):
			seen, h.content_type = &h.has_type, value
		case strings.equal_fold(name, "Authorization"):
			seen, h.authorization = &h.has_auth, value
		case strings.equal_fold(name, "Origin"):
			seen, h.origin = &h.has_origin, value
		case strings.equal_fold(name, "Content-Length"):
			n := parse_integer(value) or_return
			if n < 0 || value[0] == '-' {
				return {}, false
			}
			seen, h.content_length = &h.has_length, int(min(n, 1 << 30))
		case:
			continue
		}
		if seen^ {
			return {}, false
		}
		seen^ = true
	}
	return h, true
}

@(private)
json_type :: proc(value: string) -> bool {
	media, parameter := value, ""
	if at := strings.index_byte(value, ';'); at >= 0 {
		media, parameter = strings.trim_space(value[:at]), strings.trim_space(value[at + 1:])
	}
	return strings.equal_fold(media, "application/json") && (parameter == "" || strings.equal_fold(parameter, "charset=utf-8"))
}

@(private)
bearer_matches :: proc(header, token: string) -> bool {
	PREFIX :: "Bearer "
	if token == "" || len(header) != len(PREFIX) + len(token) || !strings.has_prefix(header, PREFIX) {
		return false
	}
	given := header[len(PREFIX):]
	return crypto.compare_constant_time(transmute([]u8)given, transmute([]u8)token) == 1
}

// status is zero when the request may proceed.
Admission :: struct {
	route:  Route,
	status: int,
	error:  string,
	allow:  string, // the method of a 405
}

@(private)
refuse :: proc(status: int, error: string) -> Admission {
	return {status = status, error = error}
}

// host is the bound authority, such as 127.0.0.1:8080.
admit_request :: proc(h: Head, host, token: string) -> Admission {
	route: Route
	method := "POST"
	switch h.target {
	case "/healthz":
		route, method = .Health, "GET"
	case "/events/emit":
		route = .Emit
	case "/graphql":
		route = .Graphql
	case:
		return refuse(404, "not_found")
	}
	if h.method != method {
		return {status = 405, error = "method_not_allowed", allow = method}
	}
	if !h.has_host || h.host != host {
		return refuse(400, "bad_request")
	}
	if route == .Health {
		if h.content_length != 0 {
			return refuse(400, "bad_request")
		}
		return {route = route}
	}
	if !h.has_auth || !bearer_matches(h.authorization, token) {
		return refuse(401, "unauthorized")
	}
	if h.has_origin && (!strings.has_prefix(h.origin, "http://") || h.origin[len("http://"):] != host) {
		return refuse(403, "forbidden")
	}
	if !h.has_type || !json_type(h.content_type) {
		return refuse(415, "unsupported_media_type")
	}
	if !h.has_length || h.content_length == 0 {
		return refuse(400, "bad_request")
	}
	if h.content_length > (MAX_ENVELOPE_BYTES if route == .Emit else MAX_GRAPHQL_BYTES) {
		return refuse(413, "payload_too_large")
	}
	return {route = route}
}
