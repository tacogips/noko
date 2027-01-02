package localweb

// Routing and authority for the local key settings extension. It only
// specialises a request that admit already accepted as Unknown_Api.
// See docs/migration/noko-legacy-web-settings.md.

SETTINGS_KEYS_PATH :: "/api/v1/settings/api-keys"
SETTINGS_SERVER_OPEN_PATH :: "/api/v1/settings/server/open"
SETTINGS_BODY_MAX :: 4096

Settings_Route :: enum u8 {
	None,
	Api_Keys_Read,
	Api_Keys_Issue,
	Api_Keys_Policy,
	Api_Keys_Revoke,
	Server_Open,
}

Settings_Verdict :: enum u8 {
	Allowed,
	Invalid_Csrf,
	Forbidden,
}

// Exact raw method and target. Queries, encodings and suffixes never match.
settings_route :: proc(method, target: string) -> Settings_Route {
	switch target {
	case SETTINGS_KEYS_PATH:
		if method == "GET" {return .Api_Keys_Read}
		if method == "POST" {return .Api_Keys_Issue}
		if method == "PUT" {return .Api_Keys_Policy}
		if method == "DELETE" {return .Api_Keys_Revoke}
	case SETTINGS_SERVER_OPEN_PATH:
		if method == "POST" {return .Server_Open}
	}
	return .None
}

// Every enabled route names the profile, the same origin and the live token.
// Every route but the read also needs the startup grant and explicit intent.
settings_authorized :: proc(
	gate: Gate,
	profile: string,
	writable: bool,
	route: Settings_Route,
	headers: []Header,
) -> Settings_Verdict {
	if route == .None {return .Forbidden}
	for h in headers {
		for banned in ([?]string{"x-riela-profile", "x-riela-csrf", "authorization", "cookie"}) {
			if eq_fold(h.name, banned) {return .Forbidden}
		}
	}
	token, has_token, token_ok := one(headers, "x-noko-csrf")
	if !token_ok || !has_token || !same_secret(token, gate.csrf) {return .Invalid_Csrf}

	selected, has_profile, profile_ok := one(headers, "x-noko-profile")
	if !profile_ok || !has_profile || selected != profile {return .Forbidden}
	host, has_host, host_ok := one(headers, "host")
	origin, has_origin, origin_ok := one(headers, "origin")
	if !host_ok || !has_host || !origin_ok || !has_origin {return .Forbidden}
	prefix := "http://localhost:" if names_port(host, "localhost:", gate.port) else "http://127.0.0.1:"
	if !names_port(origin, prefix, gate.port) {return .Forbidden}

	if route == .Api_Keys_Read {return .Allowed}
	intent, has_intent, intent_ok := one(headers, "x-noko-settings-write")
	content_type, _, type_ok := one(headers, "content-type")
	if writable && intent_ok && has_intent && intent == "1" && type_ok && json_media(content_type) {
		return .Allowed
	}
	return .Forbidden
}
