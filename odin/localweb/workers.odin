package localweb

// Routing and authority for the local worker extension. It only specialises a
// request that admit already accepted as Unknown_Api.
// See docs/migration/noko-worker-settings.md.

WORKERS_PATH :: "/api/v1/settings/workers"
WORKERS_BODY_MAX :: 1024

Workers_Route :: enum u8 {
	None,
	Read,
	Write,
	Start,
	Stop,
}

// Exact raw method and target. Queries, encodings and suffixes never match.
workers_route :: proc(method, target: string) -> Workers_Route {
	switch target {
	case WORKERS_PATH:
		if method == "GET" {return .Read}
		if method == "PUT" {return .Write}
	case WORKERS_PATH + "/start":
		if method == "POST" {return .Start}
	case WORKERS_PATH + "/stop":
		if method == "POST" {return .Stop}
	}
	return .None
}

// Every enabled operation names the profile, the same origin and the live
// token. A mutation also needs the startup grant and its explicit intent.
workers_authorized :: proc(
	gate: Gate,
	profile: string,
	writable: bool,
	route: Workers_Route,
	headers: []Header,
) -> bool {
	if route == .None {return false}
	for h in headers {
		for banned in ([?]string{"x-riela-profile", "x-riela-csrf", "authorization", "cookie"}) {
			if eq_fold(h.name, banned) {return false}
		}
	}
	selected, has_profile, profile_ok := one(headers, "x-noko-profile")
	if !profile_ok || !has_profile || selected != profile {return false}

	host, has_host, host_ok := one(headers, "host")
	origin, has_origin, origin_ok := one(headers, "origin")
	if !host_ok || !has_host || !origin_ok || !has_origin {return false}
	prefix := "http://localhost:" if names_port(host, "localhost:", gate.port) else "http://127.0.0.1:"
	if !names_port(origin, prefix, gate.port) {return false}

	token, has_token, token_ok := one(headers, "x-noko-csrf")
	if !token_ok || !has_token || !same_secret(token, gate.csrf) {return false}

	if route == .Read {return true}
	intent, has_intent, intent_ok := one(headers, "x-noko-workers-write")
	content_type, _, type_ok := one(headers, "content-type")
	return writable && intent_ok && has_intent && intent == "1" && type_ok && json_media(content_type)
}
