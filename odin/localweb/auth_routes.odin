package localweb

// Pure admission and cookie text of the passkey account routes. The host calls
// these only while an auth service is configured. See
// docs/migration/noko-legacy-web-auth-accounts.md.

AUTH_SESSION_COOKIE :: "noko_session"
AUTH_SESSION_MAX_AGE :: 28800
AUTH_TOKEN_BYTES :: 43

Auth_Route :: enum u8 {
	None,
	Status,
	Register_Options,
	Register_Finish,
	Login_Options,
	Login_Finish,
	Logout,
}

// `status` is zero for an admitted route. When `is_auth_path` is false the
// request belongs to the shared admission.
Auth_Admitted :: struct {
	is_auth_path: bool,
	route:        Auth_Route,
	status:       int,
	code:         string,
}

@(private)
Auth_Entry :: struct {
	path:  string,
	route: Auth_Route, // None marks a device route that stays unavailable
}

@(private)
AUTH_ROUTES := [?]Auth_Entry {
	{"api/v1/auth/status", .Status},
	{"api/v1/auth/logout", .Logout},
	{"api/v1/auth/register/options", .Register_Options},
	{"api/v1/auth/register/finish", .Register_Finish},
	{"api/v1/auth/login/options", .Login_Options},
	{"api/v1/auth/login/finish", .Login_Finish},
	{"api/v1/auth/device/start", .None},
	{"api/v1/auth/device/info", .None},
	{"api/v1/auth/device/poll", .None},
	{"api/v1/auth/device/cancel", .None},
}

@(private)
auth_refusal :: proc(status: int, code: string) -> Auth_Admitted {
	return {is_auth_path = true, status = status, code = code}
}

auth_admit :: proc(
	gate: Gate,
	configured_origin, method, target: string,
	headers: []Header,
	announced: u64,
	scratch: []u8,
) -> Auth_Admitted {
	host, has_host, host_ok := one(headers, "host")
	if !gate.peer_loopback || !host_ok || !has_host {return {}}
	if !names_port(host, "localhost:", gate.port) && !names_port(host, "127.0.0.1:", gate.port) {return {}}
	path := target
	for i in 0 ..< len(target) {
		if target[i] == '?' {
			path = target[:i]
			break
		}
	}
	joined, path_ok := decode_path(path, scratch)
	if !path_ok || !under(joined, "api/v1/auth") {return {}}

	route := Auth_Route.None
	known := false
	for entry in AUTH_ROUTES {
		if joined == entry.path {route, known = entry.route, true}
	}
	if !known {return auth_refusal(404, "not_found")}
	if route == .None {return auth_refusal(503, "service_unavailable")}
	expected := "GET" if route == .Status else "POST"
	if method != expected {return auth_refusal(405, "method_not_allowed")}
	if !size_admit(announced, 0, AUTH_BODY_MAX) {return auth_refusal(413, "body_too_large")}
	if route != .Status {
		origin, has_origin, origin_ok := one(headers, "origin")
		if !origin_ok || !has_origin || origin != configured_origin {return auth_refusal(403, "invalid_origin")}
		content_type, has_type, type_ok := one(headers, "content-type")
		if !type_ok || !has_type || !json_media(content_type) {return auth_refusal(415, "json_content_type_required")}
	}
	return {is_auth_path = true, route = route}
}

@(private)
token_text :: proc(text: string) -> bool {
	if len(text) != AUTH_TOKEN_BYTES {return false}
	for i in 0 ..< len(text) {
		switch text[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_':
		case:
			return false
		}
	}
	return true
}

@(private)
trim_blank :: proc(text: string) -> string {
	first, last := 0, len(text)
	for first < last && (text[first] == ' ' || text[first] == '\t') {first += 1}
	for last > first && (text[last - 1] == ' ' || text[last - 1] == '\t') {last -= 1}
	return text[first:last]
}

// The one session token of all Cookie headers. A malformed or repeated session
// cookie selects nothing.
extract_session_cookie :: proc(headers: []Header) -> (token: string, ok: bool) {
	for header in headers {
		if !eq_fold(header.name, "cookie") {continue}
		if !visible(header.value) {return "", false}
		rest := header.value
		for {
			end := 0
			for end < len(rest) && rest[end] != ';' {end += 1}
			pair := trim_blank(rest[:end])
			equals := 0
			for equals < len(pair) && pair[equals] != '=' {equals += 1}
			if equals == len(pair) {
				if pair == AUTH_SESSION_COOKIE {return "", false}
			} else if trim_blank(pair[:equals]) == AUTH_SESSION_COOKIE {
				value := pair[equals + 1:]
				if !token_text(value) || token != "" {return "", false}
				token = value
			}
			if end == len(rest) {break}
			rest = rest[end + 1:]
		}
	}
	return token, token != ""
}

// The Set-Cookie value. A cleared cookie has no token and no lifetime.
format_set_cookie :: proc(buf: []u8, token, origin: string, clear: bool) -> (string, bool) {
	if !clear && !token_text(token) {return "", false}
	digits: [20]u8
	at := len(digits)
	age := 0 if clear else AUTH_SESSION_MAX_AGE
	for {
		at -= 1
		digits[at] = u8('0' + age % 10)
		age /= 10
		if age == 0 {break}
	}
	secure := len(origin) >= 8 && origin[:8] == "https://"
	parts := [?]string {
		AUTH_SESSION_COOKIE,
		"=",
		"" if clear else token,
		"; Path=/; HttpOnly; SameSite=Strict; Max-Age=",
		string(digits[at:]),
		"; Secure" if secure else "",
	}
	n := 0
	for part in parts {
		if len(part) > len(buf) - n {return "", false}
		n += copy(buf[n:], part)
	}
	return string(buf[:n]), true
}
