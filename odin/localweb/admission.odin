// Package localweb holds the pure decisions of the loopback web host.
// Every procedure borrows its facts for one call and returns values without
// handles. There is no transport, filesystem, database, CLI or provider here.
// See docs/migration/noko-local-web-and-health.md.
package localweb

HEADER_MAX :: 32 * 1024
AUTH_BODY_MAX :: 64 * 1024
API_BODY_MAX :: 2 * 1024 * 1024
GRAPHQL_BODY_MAX :: 5 * 1024 * 1024
BEARER_MAX :: 256
READ_LIMIT_MS :: 15_000

Header :: struct {
	name, value: string,
}

Gate :: struct {
	port:          u16, // the bound port
	csrf:          string, // live token of this host
	peer_loopback: bool,
}

// What an admitted request selects. No action confers mutation rights.
Action :: enum u8 {
	Health,
	Overview,
	Bootstrap,
	Unknown_Api,
	Auth_Unavailable,
	Unknown_Auth,
	Not_Found,
}

Reject :: enum u8 {
	None,
	Invalid_Host,
	Invalid_Path,
	Not_Found,
	Method_Not_Allowed,
	Body_Too_Large,
	Media_Type,
	Invalid_Origin,
	Invalid_Csrf,
	Invalid_Profile,
	Invalid_Bearer,
}

Admitted :: struct {
	action: Action,
	cap:    u64, // streamed body limit
}

// Proven in proofs/Admission.lean.
size_admit :: proc(announced, accumulated, cap: u64) -> bool {
	return announced <= cap && accumulated <= cap
}

// The guarded comparison made before every addition of body bytes.
append_fits :: proc(accumulated, incoming, cap: u64) -> bool {
	return accumulated <= cap && incoming <= cap - accumulated
}

read_expired :: proc(elapsed_ms: i64) -> bool {
	return elapsed_ms >= READ_LIMIT_MS
}

reject_status :: proc(r: Reject) -> (status: int, code: string) {
	switch r {
	case .None: return 200, ""
	case .Invalid_Host: return 403, "invalid_host"
	case .Invalid_Path: return 400, "invalid_path"
	case .Not_Found: return 404, "not_found"
	case .Method_Not_Allowed: return 405, "method_not_allowed"
	case .Body_Too_Large: return 413, "body_too_large"
	case .Media_Type: return 415, "json_content_type_required"
	case .Invalid_Origin: return 403, "invalid_origin"
	case .Invalid_Csrf: return 403, "invalid_csrf"
	case .Invalid_Profile: return 403, "invalid_profile"
	case .Invalid_Bearer: return 401, "invalid_bearer"
	}
	return 500, "internal"
}

eq_fold :: proc(a, b: string) -> bool {
	if len(a) != len(b) {return false}
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x >= 'A' && x <= 'Z' {x += 32}
		if y >= 'A' && y <= 'Z' {y += 32}
		if x != y {return false}
	}
	return true
}

@(private)
same_secret :: proc(supplied, live: string) -> bool {
	if len(live) == 0 || len(supplied) != len(live) {return false}
	difference: u8 = 0
	for i in 0 ..< len(live) {
		difference |= supplied[i] ~ live[i]
	}
	return difference == 0
}

@(private)
visible :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		c := s[i]
		if c != '\t' && (c < 0x20 || c > 0x7e) {return false}
	}
	return true
}

// At most one occurrence with visible ASCII content.
@(private)
one :: proc(headers: []Header, name: string) -> (value: string, present: bool, ok: bool) {
	for h in headers {
		if !eq_fold(h.name, name) {continue}
		if present || !visible(h.value) {return "", false, false}
		value, present = h.value, true
	}
	return value, present, true
}

// "prefix" followed by the canonical decimal port and nothing else.
@(private)
names_port :: proc(value, prefix: string, port: u16) -> bool {
	if len(value) <= len(prefix) || value[:len(prefix)] != prefix {return false}
	digits := value[len(prefix):]
	if len(digits) > 5 || (len(digits) > 1 && digits[0] == '0') {return false}
	number := 0
	for i in 0 ..< len(digits) {
		if digits[i] < '0' || digits[i] > '9' {return false}
		number = number * 10 + int(digits[i] - '0')
	}
	return number == int(port)
}

@(private)
hex_value :: proc(c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9': return c - '0', true
	case 'a' ..= 'f': return c - 'a' + 10, true
	case 'A' ..= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

// Decode each segment once into scratch and join with '/'. A decoded segment
// never contains a separator, so the joined form is unambiguous.
@(private)
decode_path :: proc(path: string, scratch: []u8) -> (joined: string, ok: bool) {
	if len(path) == 0 || path[0] != '/' || len(path) > len(scratch) {return "", false}
	if path == "/" {return "", true}
	n := 0
	i := 1
	for {
		start := n
		for i < len(path) && path[i] != '/' {
			c := path[i]
			if c == '#' || c == '?' {return "", false}
			if c == '%' {
				if i + 2 >= len(path) {return "", false}
				high, high_ok := hex_value(path[i + 1])
				low, low_ok := hex_value(path[i + 2])
				if !high_ok || !low_ok {return "", false}
				c = high * 16 + low
				i += 3
			} else {
				i += 1
			}
			if c < 0x20 || c == 0x7f || c == '/' || c == '\\' {return "", false}
			scratch[n] = c
			n += 1
		}
		segment := string(scratch[start:n])
		if segment == "" || segment == "." || segment == ".." || !valid_utf8(segment) {return "", false}
		if i >= len(path) {break}
		scratch[n] = '/'
		n += 1
		i += 1
	}
	return string(scratch[:n]), true
}

@(private)
under :: proc(path, root: string) -> bool {
	if len(path) < len(root) || path[:len(root)] != root {return false}
	return len(path) == len(root) || path[len(root)] == '/'
}

@(private)
AUTH_PATHS := [?]string {
	"api/v1/auth/status",
	"api/v1/auth/logout",
	"api/v1/auth/register/options",
	"api/v1/auth/register/finish",
	"api/v1/auth/login/options",
	"api/v1/auth/login/finish",
	"api/v1/auth/device/start",
	"api/v1/auth/device/info",
	"api/v1/auth/device/poll",
	"api/v1/auth/device/cancel",
}

@(private)
classify :: proc(method, path: string) -> (Admitted, Reject) {
	get := method == "GET"
	read_only := get || method == "HEAD"
	if path == "api/v1/pairing/redeem" || path == "distributed/v1/worker" {return {}, .Not_Found}
	if under(path, "api/v1/auth") {
		for known in AUTH_PATHS {
			if path == known {return {.Auth_Unavailable, AUTH_BODY_MAX}, .None}
		}
		return {.Unknown_Auth, AUTH_BODY_MAX}, .None
	}
	if path == "healthz" {
		if !get {return {}, .Method_Not_Allowed}
		return {.Health, 0}, .None
	}
	if path == "overview" {
		if !get {return {}, .Method_Not_Allowed}
		return {.Overview, 0}, .None
	}
	if path == "graphql" {
		if method != "POST" {return {}, .Method_Not_Allowed}
		return {.Not_Found, GRAPHQL_BODY_MAX}, .None
	}
	if under(path, "api/v1/workflow-editor/generations") {return {}, .Not_Found}
	if len(path) > len("api/v1/") && under(path, "api/v1") {
		if get && path == "api/v1/bootstrap" {return {.Bootstrap, API_BODY_MAX}, .None}
		return {.Unknown_Api, API_BODY_MAX}, .None
	}
	reserved := [?]string{"api", "graphql", "healthz", "overview", "distributed", "note"}
	for root in reserved {
		if under(path, root) {return {}, .Not_Found}
	}
	if read_only {return {.Not_Found, 0}, .None}
	return {}, .Method_Not_Allowed
}

// Admission before dispatch. target is the raw request target. scratch holds
// the decoded path for this call and must be at least as long as the path.
admit :: proc(
	gate: Gate,
	method, target: string,
	headers: []Header,
	announced: u64,
	scratch: []u8,
) -> (
	admitted: Admitted,
	reject: Reject,
) {
	host, has_host, host_ok := one(headers, "host")
	if !gate.peer_loopback || !host_ok || !has_host {return {}, .Invalid_Host}
	local_name := names_port(host, "localhost:", gate.port)
	if !local_name && !names_port(host, "127.0.0.1:", gate.port) {return {}, .Invalid_Host}

	path := target
	for i in 0 ..< len(target) {
		if target[i] == '?' {
			path = target[:i]
			break
		}
	}
	joined, path_ok := decode_path(path, scratch)
	if !path_ok {return {}, .Invalid_Path}
	selected, refused := classify(method, joined)
	if refused != .None {return {}, refused}
	if !size_admit(announced, 0, selected.cap) {return {}, .Body_Too_Large}

	_, _, type_ok := one(headers, "content-type")
	if !type_ok {return {}, .Media_Type}
	_, has_origin, origin_ok := one(headers, "origin")
	if !origin_ok {return {}, .Invalid_Origin}
	_, has_csrf, csrf_ok := one(headers, "x-noko-csrf")
	_, has_legacy, legacy_ok := one(headers, "x-riela-csrf")
	if !csrf_ok || !legacy_ok || (has_csrf && has_legacy) {return {}, .Invalid_Csrf}
	_, has_profile, profile_ok := one(headers, "x-noko-profile")
	_, has_old_profile, old_profile_ok := one(headers, "x-riela-profile")
	if !profile_ok || !old_profile_ok || (has_profile && has_old_profile) {return {}, .Invalid_Profile}
	authorization, has_authorization, authorization_ok := one(headers, "authorization")
	if !authorization_ok || (has_authorization && !bearer_ok(authorization)) {return {}, .Invalid_Bearer}

	browser := has_origin || has_csrf || has_legacy || has_profile || has_old_profile
	if browser && method != "GET" && method != "HEAD" {
		if refusal := write_admit(gate, headers); refusal != .None {return {}, refusal}
	}
	return selected, .None
}

// The stricter gate of a local write, applied after admit. Browser headers are
// required even from other clients: matching Origin, live CSRF token, the exact
// served profile and a JSON body.
admit_write :: proc(gate: Gate, headers: []Header, profile: string) -> Reject {
	host, has_host, host_ok := one(headers, "host")
	if !gate.peer_loopback || !host_ok || !has_host {return .Invalid_Host}
	prefix := "http://localhost:" if names_port(host, "localhost:", gate.port) else "http://127.0.0.1:"
	origin, has_origin, origin_ok := one(headers, "origin")
	if !origin_ok || !has_origin || !names_port(origin, prefix, gate.port) {return .Invalid_Origin}
	csrf, has_csrf, csrf_ok := one(headers, "x-noko-csrf")
	legacy, has_legacy, legacy_ok := one(headers, "x-riela-csrf")
	if !csrf_ok || !legacy_ok || has_csrf == has_legacy || !same_secret(csrf if has_csrf else legacy, gate.csrf) {
		return .Invalid_Csrf
	}
	named, has_named, named_ok := one(headers, "x-noko-profile")
	old, has_old, old_ok := one(headers, "x-riela-profile")
	if !named_ok || !old_ok || has_named == has_old || (named if has_named else old) != profile {
		return .Invalid_Profile
	}
	content_type, _, type_ok := one(headers, "content-type")
	if !type_ok || !json_media(content_type) {return .Media_Type}
	return .None
}

// The once-decoded path of an already admitted target, without its leading
// slash. canonical means the raw target spelled exactly that and had no query.
write_path :: proc(target: string, scratch: []u8) -> (joined: string, canonical: bool, ok: bool) {
	path := target
	for i in 0 ..< len(target) {
		if target[i] == '?' {
			path = target[:i]
			break
		}
	}
	joined, ok = decode_path(path, scratch)
	canonical = ok && len(target) == len(joined) + 1 && target[1:] == joined
	return
}

// The checks of a mutation: matching Origin, live token and JSON media. A route
// with write authority applies this even when no browser header is present.
write_admit :: proc(gate: Gate, headers: []Header) -> Reject {
	host, _, _ := one(headers, "host")
	prefix := "http://localhost:" if names_port(host, "localhost:", gate.port) else "http://127.0.0.1:"
	origin, has_origin, origin_ok := one(headers, "origin")
	if !origin_ok || !has_origin || !names_port(origin, prefix, gate.port) {return .Invalid_Origin}
	csrf, has_csrf, csrf_ok := one(headers, "x-noko-csrf")
	legacy, _, legacy_ok := one(headers, "x-riela-csrf")
	token := csrf if has_csrf else legacy
	if !csrf_ok || !legacy_ok || !same_secret(token, gate.csrf) {return .Invalid_Csrf}
	content_type, _, type_ok := one(headers, "content-type")
	if !type_ok || !json_media(content_type) {return .Media_Type}
	return .None
}

@(private)
bearer_ok :: proc(value: string) -> bool {
	if len(value) > BEARER_MAX || len(value) < 8 || !eq_fold(value[:7], "bearer ") {return false}
	for i in 7 ..< len(value) {
		if value[i] <= 0x20 || value[i] == 0x7f {return false}
	}
	return true
}

@(private)
json_media :: proc(value: string) -> bool {
	end := 0
	for end < len(value) && value[end] != ';' {end += 1}
	start := 0
	for start < end && (value[start] == ' ' || value[start] == '\t') {start += 1}
	for end > start && (value[end - 1] == ' ' || value[end - 1] == '\t') {end -= 1}
	return eq_fold(value[start:end], "application/json")
}
