package localweb

// Decisions of the mounted device authorization routes
// (docs/migration/noko-legacy-web-auth-device.md). admit stays unchanged and
// still classifies these paths as Auth_Unavailable. A host with a mounted
// store specializes them with device_route and device_admit, and every other
// host keeps the 503 reply.

import "core:unicode/utf8"

Device_Route :: enum u8 {
	None,
	Start,
	Info,
	Poll,
	Cancel,
}

DEVICE_START_TARGET :: "/api/v1/auth/device/start"
DEVICE_INFO_TARGET :: "/api/v1/auth/device/info"
DEVICE_POLL_TARGET :: "/api/v1/auth/device/poll"
DEVICE_CANCEL_TARGET :: "/api/v1/auth/device/cancel"

// Only the exact raw target selects a route. Queries, escapes and trailing
// slashes do not.
device_route :: proc(target: string) -> Device_Route {
	switch target {
	case DEVICE_START_TARGET: return .Start
	case DEVICE_INFO_TARGET: return .Info
	case DEVICE_POLL_TARGET: return .Poll
	case DEVICE_CANCEL_TARGET: return .Cancel
	}
	return .None
}

// Applied after admit, which settled peer, Host, duplicates, size and any
// browser header. Native routes refuse browser headers. The browser route needs
// the configured origin and the live CSRF token.
device_admit :: proc(gate: Gate, method: string, route: Device_Route, headers: []Header, configured_origin: string) -> Reject {
	if route == .None {return .Not_Found}
	if method != "POST" {return .Method_Not_Allowed}
	origin, has_origin, origin_ok := one(headers, "origin")
	if !origin_ok {return .Invalid_Origin}
	if route == .Info {
		if !has_origin || origin != configured_origin {return .Invalid_Origin}
		return write_admit(gate, headers)
	}
	_, has_csrf, csrf_ok := one(headers, "x-noko-csrf")
	_, has_legacy, legacy_ok := one(headers, "x-riela-csrf")
	if has_origin || has_csrf || has_legacy || !csrf_ok || !legacy_ok {return .Invalid_Origin}
	content_type, _, type_ok := one(headers, "content-type")
	if !type_ok || !json_media(content_type) {return .Media_Type}
	return .None
}

// The members of one request body. Both borrow the caller's scratch.
Device_Body :: struct {
	device_id, device_secret: string,
}

@(private = "file")
Member :: enum u8 {
	Device_Id,
	Device_Secret,
}

@(private = "file")
MEMBER_NAMES := [Member]string {
	.Device_Id     = "deviceID",
	.Device_Secret = "deviceSecret",
}

@(private = "file")
Json_Cursor :: struct {
	data:    []u8,
	at:      int,
	scratch: []u8, // decoded strings, never longer than data
	used:    int,
}

@(private = "file")
json_space :: proc(c: ^Json_Cursor) {
	for c.at < len(c.data) {
		switch c.data[c.at] {
		case ' ', '\t', '\r', '\n': c.at += 1
		case: return
		}
	}
}

@(private = "file")
json_take :: proc(c: ^Json_Cursor, want: u8) -> bool {
	json_space(c)
	if c.at >= len(c.data) || c.data[c.at] != want {return false}
	c.at += 1
	return true
}

@(private = "file")
json_hex4 :: proc(c: ^Json_Cursor) -> (value: rune, ok: bool) {
	if len(c.data) - c.at < 4 {return 0, false}
	for _ in 0 ..< 4 {
		digit := hex_value(c.data[c.at]) or_return
		value = value * 16 + rune(digit)
		c.at += 1
	}
	return value, true
}

@(private = "file")
json_put :: proc(c: ^Json_Cursor, bytes: []u8) -> bool {
	if len(bytes) > len(c.scratch) - c.used {return false}
	c.used += copy(c.scratch[c.used:], bytes)
	return true
}

// The character after a backslash.
@(private = "file")
json_escape :: proc(c: ^Json_Cursor) -> bool {
	if c.at >= len(c.data) {return false}
	kind := c.data[c.at]
	c.at += 1
	out: [1]u8
	switch kind {
	case '"', '\\', '/': out[0] = kind
	case 'b': out[0] = '\b'
	case 'f': out[0] = '\f'
	case 'n': out[0] = '\n'
	case 'r': out[0] = '\r'
	case 't': out[0] = '\t'
	case 'u':
		code := json_hex4(c) or_return
		if code >= 0xdc00 && code <= 0xdfff {return false}
		if code >= 0xd800 && code <= 0xdbff {
			if len(c.data) - c.at < 2 || c.data[c.at] != '\\' || c.data[c.at + 1] != 'u' {return false}
			c.at += 2
			low := json_hex4(c) or_return
			if low < 0xdc00 || low > 0xdfff {return false}
			code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00)
		}
		encoded, n := utf8.encode_rune(code)
		return json_put(c, encoded[:n])
	case: return false
	}
	return json_put(c, out[:])
}

@(private = "file")
json_string :: proc(c: ^Json_Cursor) -> (value: string, ok: bool) {
	if !json_take(c, '"') {return "", false}
	start := c.used
	for c.at < len(c.data) {
		b := c.data[c.at]
		switch {
		case b == '"':
			c.at += 1
			return string(c.scratch[start:c.used]), true
		case b < 0x20: return "", false
		case b == '\\':
			c.at += 1
			if !json_escape(c) {return "", false}
		case:
			if !json_put(c, c.data[c.at:c.at + 1]) {return "", false}
			c.at += 1
		}
	}
	return "", false
}

// One object holding exactly the string members of the route, each once. scratch
// must be at least as long as body.
device_parse :: proc(route: Device_Route, body, scratch: []u8) -> (parsed: Device_Body, ok: bool) {
	wanted: bit_set[Member]
	switch route {
	case .None: return {}, false
	case .Start:
	case .Info: wanted = {.Device_Id}
	case .Poll, .Cancel: wanted = {.Device_Id, .Device_Secret}
	}
	if !utf8.valid_string(string(body)) {return {}, false}
	cursor := Json_Cursor{data = body, scratch = scratch}
	if !json_take(&cursor, '{') {return {}, false}
	seen: bit_set[Member]
	if !json_take(&cursor, '}') {
		for {
			key := json_string(&cursor) or_return
			member: Member
			found := false
			for name, candidate in MEMBER_NAMES {
				if name == key {member, found = candidate, true}
			}
			if !found || member not_in wanted || member in seen {return {}, false}
			seen += {member}
			if !json_take(&cursor, ':') {return {}, false}
			value := json_string(&cursor) or_return
			switch member {
			case .Device_Id: parsed.device_id = value
			case .Device_Secret: parsed.device_secret = value
			}
			if json_take(&cursor, '}') {break}
			if !json_take(&cursor, ',') {return {}, false}
		}
	}
	json_space(&cursor)
	if seen != wanted || cursor.at != len(cursor.data) {return {}, false}
	return parsed, true
}
