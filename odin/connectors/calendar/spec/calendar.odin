// Pure saved Calendar grammar, shared by the compiler and the connector.
package calendar_spec

import "core:strings"
import "core:unicode/utf8"

FAMILY :: "calendar"
VERSION :: 1
HOST :: "www.googleapis.com"
BASE :: "https://" + HOST + "/calendar/v3/"
MAX_URL :: 8192
MAX_BODY :: 65536

ID :: enum u8 {Invalid, Calendars, Events, Event, Free_Busy, Create, Update, Delete, Raw_Read, Raw_Write, Raw_Delete}
Option :: enum u8 {Invalid, Calendar, Event, Body, Method, Path, Access}
Role :: enum u8 {Invalid, Reader, Writer}
Effect :: enum u8 {Invalid, Read, Write, Delete}

Row :: struct {
	id: ID,
	name: string,
	effect: Effect,
	required, allowed: bit_set[Option],
}

@(rodata)
NAMES := [Option]string{.Invalid = "", .Calendar = "calendar", .Event = "id", .Body = "body", .Method = "method", .Path = "path", .Access = "access"}

@(private, rodata)
ROWS := #partial [ID]Row{
	.Calendars = {.Calendars, "calendars", .Read, {}, {}},
	.Events = {.Events, "events", .Read, {.Calendar}, {.Calendar}},
	.Event = {.Event, "event", .Read, {.Calendar, .Event}, {.Calendar, .Event}},
	.Free_Busy = {.Free_Busy, "free_busy", .Read, {.Body}, {.Body}},
	.Create = {.Create, "create", .Write, {.Calendar, .Body}, {.Calendar, .Body}},
	.Update = {.Update, "update", .Write, {.Calendar, .Event, .Body}, {.Calendar, .Event, .Body}},
	.Delete = {.Delete, "delete", .Delete, {.Calendar, .Event}, {.Calendar, .Event}},
	.Raw_Read = {.Raw_Read, "raw_read", .Read, {.Method, .Path, .Access}, {.Method, .Path, .Access}},
	.Raw_Write = {.Raw_Write, "raw_write", .Write, {.Method, .Path, .Access}, {.Method, .Path, .Access, .Body}},
	.Raw_Delete = {.Raw_Delete, "raw_delete", .Delete, {.Method, .Path, .Access}, {.Method, .Path, .Access, .Body}},
}

Selection :: struct {
	id: ID,
	args: [Option]string,
}

get :: proc(id: ID) -> Row {
	if int(id) >= len(ROWS) {return {}}
	return ROWS[id]
}

resolve :: proc "contextless" (name: string) -> ID {
	if name == "" {return .Invalid}
	for row in ROWS {
		if row.name == name {return row.id}
	}
	return .Invalid
}

role :: proc(s: Selection) -> Role {
	row := get(s.id)
	if row.id == .Invalid {return .Invalid}
	return .Writer if row.effect != .Read || s.args[.Access] == "write" else .Reader
}

// Same local alias grammar as auth.valid_name, without importing the store.
account_valid :: proc(account: string) -> bool {
	if len(account) == 0 || len(account) > 64 {return false}
	for i in 0..<len(account) {
		c := account[i]
		if c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || i > 0 && (c == '-' || c == '_') {continue}
		return false
	}
	return true
}

@(private)
segment_size :: proc(s: string) -> int {
	if s == "" || s == "." || s == ".." {return 0}
	n := 0
	for c in transmute([]u8)s {
		switch c {
		case 'A'..='Z', 'a'..='z', '0'..='9', '-', '.', '_', '~': n += 1
		case: n += 3
		}
	}
	return n
}

@(private)
raw_path_valid :: proc(given: string, suffix_bytes: int) -> bool {
	if strings.index_any(given, "%\\#") >= 0 || strings.contains(given, "://") {return false}
	path := strings.trim_prefix(given, "/")
	n := len(BASE) + suffix_bytes
	for {
		segment, slash, rest := strings.partition(path, "/")
		if n == len(BASE) + suffix_bytes && strings.index_byte(segment, ':') >= 0 {return false}
		size := segment_size(segment)
		if size == 0 {return false}
		n += size + len(slash)
		if slash == "" {break}
		path = rest
	}
	return n <= MAX_URL
}

@(private)
query_key_allowed :: proc(name: string) -> bool {
	if len(name) == 0 {return false}
	normalized: [MAX_URL]u8
	n := 0
	for c in transmute([]u8)name {
		switch c {
		case 'A'..='Z': normalized[n] = c + ('a' - 'A')
		case 'a'..='z', '0'..='9': normalized[n] = c
		case '_': continue
		case: return false
		}
		n += 1
	}
	switch string(normalized[:n]) {
	case "", "key", "apikey", "xgoogapikey", "accesstoken", "oauthtoken", "idtoken", "refreshtoken",
	     "authorization", "auth", "bearer", "token", "clientsecret", "assertion",
	     "credential", "credentials", "method", "httpmethod", "methodoverride", "httpmethodoverride",
	     "xhttpmethod", "xhttpmethodoverride", "xmethodoverride":
		return false
	}
	return true
}

@(private)
query_valid :: proc(query: string) -> bool {
	rest := query
	for {
		pair, amp, next := strings.partition(rest, "&")
		name, _, value := strings.partition(pair, "=")
		if !query_key_allowed(name) {return false}
		prior := query[:len(query) - len(rest)]
		for prior != "" {
			part, _, tail := strings.partition(prior, "&")
			other, _, _ := strings.partition(part, "=")
			if strings.equal_fold(name, other) {return false}
			prior = tail
		}
		for i := 0; i < len(value); i += 1 {
			c := value[i]
			if c < 0x21 || c > 0x7e || c == '#' || c == '\\' || c == ';' {return false}
			if c == '%' {
				if len(value) - i < 3 {return false}
				for digit in transmute([]u8)value[i+1:i+3] {
					if strings.index_byte("0123456789ABCDEFabcdef", digit) < 0 {return false}
				}
				i += 2
			}
		}
		if amp == "" {return true}
		rest = next
	}
}

valid :: proc(s: Selection) -> bool {
	row := get(s.id)
	if row.id == .Invalid {return false}
	present: bit_set[Option]
	for value, key in s.args {
		if value == "" {continue}
		limit := MAX_BODY if key == .Body else MAX_URL
		if len(value) > limit || !utf8.valid_string(value) || strings.index_byte(value, 0) >= 0 {return false}
		present += {key}
	}
	if present & row.allowed != present || present & row.required != row.required {return false}
	if .Method in present {
		method, access := s.args[.Method], s.args[.Access]
		#partial switch s.id {
		case .Raw_Read:
			if method != "GET" || (access != "auto" && access != "read" && access != "write") {return false}
		case .Raw_Write:
			if access != "write" || (method != "POST" && method != "PUT" && method != "PATCH") {return false}
		case .Raw_Delete:
			if access != "write" || method != "DELETE" {return false}
		case: return false
		}
		path, mark, query := strings.partition(s.args[.Path], "?")
		return raw_path_valid(path, len(mark) + len(query)) && (mark == "" || query_valid(query))
	}
	n := len(BASE) + len("calendars//events")
	for option in ([2]Option{.Calendar, .Event}) {
		if option not_in present {continue}
		size := segment_size(s.args[option])
		if size == 0 {return false}
		n += size
		if option == .Event {n += 1}
	}
	return n <= MAX_URL
}
