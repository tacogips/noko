package providertransport

// Pure decisions of the provider HTTPS dialer (docs/migration/noko-provider-transport.md).
//
// Nothing here allocates, performs I/O, reads a clock or calls a callback.
// Every length is bounded by a constant below or by the argument itself.

import "../../vendor/odin-http-client/odin/http"

// The closed set of approved public destinations.
Destination :: enum u8 {
	None,
	OpenAi,
	Anthropic,
	Gemini,
	OpenRouter,
	Cursor_Api,
	OpenRouter_Decisions,
	OpenRouter_Extractions,
	TypeSafe_SystemOne,
}

PUBLIC_PORT :: 443
MAX_MODEL_BYTES :: 256
MAX_ANSWER_RECORDS :: 64

Denial :: enum u8 {
	None,
	Unknown_Destination,
	Not_Tls,
	Not_Dns,
	Loopback,
	Port,
	Host,
	Authority,
	Origin,
	Model,
	Empty_Answer,
	Too_Many_Records,
	Mixed_Answer,
}

host_of :: proc "contextless" (d: Destination) -> string {
	#partial switch d {
	case .OpenAi:     return "api.openai.com"
	case .Anthropic:  return "api.anthropic.com"
	case .Gemini:     return "generativelanguage.googleapis.com"
	case .OpenRouter, .OpenRouter_Decisions, .OpenRouter_Extractions:
		return "openrouter.ai"
	case .Cursor_Api: return "api.cursor.com"
	case .TypeSafe_SystemOne: return "api.typesafe.ai"
	}
	return ""
}

GEMINI_PREFIX :: "/v1beta/models/"
GEMINI_SUFFIX :: ":streamGenerateContent?alt=sse"

// The Segment rule of profilemodels, repeated because this package builds alone.
model_valid :: proc "contextless" (model: string) -> bool {
	if len(model) == 0 || len(model) > MAX_MODEL_BYTES || model[0] == '-' || model == "." || model == ".." { return false }
	for i in 0 ..< len(model) {
		if model[i] < 0x21 || model[i] > 0x7e { return false }
	}
	return true
}

// True when `path` is exactly the percent-encoded form of `model`: RFC 3986
// unreserved bytes stay, every other byte is %XX in upper case.
segment_is :: proc "contextless" (path, model: string) -> bool {
	hex := "0123456789ABCDEF"
	at := 0
	for i in 0 ..< len(model) {
		c := model[i]
		if (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '.' || c == '-' || c == '_' || c == '~' {
			if at >= len(path) || path[at] != c { return false }
			at += 1
			continue
		}
		if len(path) - at < 3 || path[at] != '%' || path[at + 1] != hex[c >> 4] || path[at + 2] != hex[c & 15] { return false }
		at += 3
	}
	return at == len(path)
}

// Byte-exact origin check. Only Gemini substitutes the admitted model.
origin_allowed :: proc "contextless" (d: Destination, origin, model: string) -> bool {
	#partial switch d {
	case .OpenAi:     return origin == "/v1/responses"
	case .Anthropic:  return origin == "/v1/messages"
	case .OpenRouter: return origin == "/api/v1/chat/completions"
	case .Cursor_Api: return origin == "/v0/agents"
	case .OpenRouter_Decisions: return origin == "/api/alpha/decisions"
	case .OpenRouter_Extractions: return origin == "/api/alpha/extractions"
	case .TypeSafe_SystemOne: return origin == "/v1/systemone"
	case .Gemini:
		if !model_valid(model) { return false }
		if len(origin) < len(GEMINI_PREFIX) + len(GEMINI_SUFFIX) { return false }
		mid := len(origin) - len(GEMINI_SUFFIX)
		return origin[:len(GEMINI_PREFIX)] == GEMINI_PREFIX && origin[mid:] == GEMINI_SUFFIX &&
		       segment_is(origin[len(GEMINI_PREFIX):mid], model)
	}
	return false
}

// Call before handing a typed request to the HTTP parser. The original URI
// must be exactly "https://" + host_of(d) + the origin of this operation.
// target_check must still run on the parsed target at the dial boundary.
typed_uri_allowed :: proc "contextless" (d: Destination, uri: string) -> bool {
	#partial switch d {
	case .OpenRouter_Decisions, .OpenRouter_Extractions, .TypeSafe_SystemOne:
		scheme := "https://"
		host := host_of(d)
		origin_at := len(scheme) + len(host)
		return len(uri) > origin_at && uri[:len(scheme)] == scheme &&
		       uri[len(scheme):origin_at] == host && origin_allowed(d, uri[origin_at:], "")
	}
	return false
}

// The trusted host picks the row. The parsed request must equal it byte for
// byte. Never normalizes. Explicit :443, case variants, trailing dots,
// literals and userinfo all fail because the authority must equal the host.
target_check :: proc "contextless" (d: Destination, t: ^http.Target, model: string) -> Denial {
	host := host_of(d)
	if len(host) == 0 { return .Unknown_Destination }
	if t == nil || !t.tls { return .Not_Tls }
	if t.kind != .Dns { return .Not_Dns }
	if t.loopback { return .Loopback }
	if t.port != PUBLIC_PORT { return .Port }
	if t.host != host { return .Host }
	if t.authority != host { return .Authority }
	if d == .Gemini && !model_valid(model) { return .Model }
	if !origin_allowed(d, t.origin, model) { return .Origin }
	return .None
}

// ---------------------------------------------------------------- addresses

Family :: enum u8 {
	V4,
	V6,
}

Addr :: struct {
	family: Family,
	b:      [16]u8, // V4 uses the first four bytes
}

Prefix :: struct {
	n:    [4]u8, // leading bytes, at most 32 bits are compared
	bits: uint,
}

@(private)
prefix_match :: proc "contextless" (b: [16]u8, p: Prefix) -> bool {
	left := p.bits
	for i in 0 ..< 4 {
		if left == 0 { break }
		take := left if left < 8 else 8
		mask := u8(0xff << (8 - take))
		if (b[i] & mask) != (p.n[i] & mask) { return false }
		left -= take
	}
	return true
}

// Frozen special-use table. Default denial. Sources are the IANA special
// purpose registries as reviewed with this design. No claim about future
// routability.
@(rodata)
v4_denied := [?]Prefix {
	{{0, 0, 0, 0}, 8},
	{{10, 0, 0, 0}, 8},
	{{100, 64, 0, 0}, 10},
	{{127, 0, 0, 0}, 8},
	{{169, 254, 0, 0}, 16},
	{{172, 16, 0, 0}, 12},
	{{192, 0, 0, 0}, 24},
	{{192, 0, 2, 0}, 24},
	{{192, 88, 99, 0}, 24},
	{{192, 168, 0, 0}, 16},
	{{198, 18, 0, 0}, 15},
	{{198, 51, 100, 0}, 24},
	{{203, 0, 113, 0}, 24},
	{{224, 0, 0, 0}, 4},
	{{240, 0, 0, 0}, 4}, // includes limited broadcast
}

// Inside 2000::/3 only. Everything else is denied by default.
@(rodata)
v6_denied := [?]Prefix {
	{{0x20, 0x01, 0x00, 0x00}, 23}, // 2001::/23 protocol assignments and Teredo
	{{0x20, 0x01, 0x0d, 0xb8}, 32}, // documentation
	{{0x20, 0x02, 0x00, 0x00}, 16}, // 6to4
	{{0x3f, 0xff, 0x00, 0x00}, 20}, // documentation
}

// Ordinary allocated global unicast only.
addr_public :: proc "contextless" (a: Addr) -> bool {
	switch a.family {
	case .V4:
		for r in v4_denied {
			if prefix_match(a.b, r) { return false }
		}
		return true
	case .V6:
		if (a.b[0] & 0xe0) != 0x20 { return false } // 2000::/3 only
		for r in v6_denied {
			if prefix_match(a.b, r) { return false }
		}
		return true
	}
	return false
}

// Validates the whole finite snapshot. One bad record rejects the set in
// either order. On success the pin is the first record in snapshot order.
answer_select :: proc "contextless" (answers: []Addr) -> (pin: Addr, denial: Denial) {
	if len(answers) == 0 { return {}, .Empty_Answer }
	if len(answers) > MAX_ANSWER_RECORDS { return {}, .Too_Many_Records }
	for a in answers {
		if !addr_public(a) { return {}, .Mixed_Answer }
	}
	return answers[0], .None
}

addr_equal :: proc "contextless" (x, y: Addr, port_x, port_y: u16) -> bool {
	if x.family != y.family || port_x != port_y { return false }
	n := 4 if x.family == .V4 else 16
	for i in 0 ..< n {
		if x.b[i] != y.b[i] { return false }
	}
	return true
}

// ---------------------------------------------------------------- time

MS_TO_NS :: i64(1_000_000)
SECOND_NS :: i64(1_000_000_000)
CONNECT_CAP_NS :: 10 * SECOND_NS
HEAD_CAP_NS :: 60 * SECOND_NS
IDLE_CAP_NS :: 60 * SECOND_NS
POLL_CAP_NS :: 20 * MS_TO_NS

Time_Fault :: enum u8 {
	None,
	Regression,
	Overflow,
	Exhausted,
	Epoch,
}

// Converts a host millisecond end to nanoseconds with checked arithmetic.
ms_to_ns :: proc "contextless" (ms: i64) -> (ns: i64, ok: bool) {
	if ms < 0 || ms > max(i64) / MS_TO_NS { return 0, false }
	return ms * MS_TO_NS, true
}

// Adds a cap to a start without wrapping, then intersects with the turn end.
phase_end :: proc "contextless" (start, cap, turn_end: i64) -> (end: i64, fault: Time_Fault) {
	if cap < 0 || start < 0 || turn_end < 0 { return 0, .Epoch }
	if start > max(i64) - cap { return 0, .Overflow }
	end = start + cap
	if turn_end < end { end = turn_end }
	return end, .None
}

// Clock check before every wait. Equality expires.
clock_check :: proc "contextless" (start, previous, now, end: i64) -> Time_Fault {
	if now < start || now < previous { return .Regression }
	if now >= end { return .Exhausted }
	return .None
}

// The next wait slice is the smaller of the poll cap and the remaining time.
wait_slice :: proc "contextless" (now, end: i64) -> i64 {
	if now >= end { return 0 }
	rem := end - now
	return rem if rem < POLL_CAP_NS else POLL_CAP_NS
}
