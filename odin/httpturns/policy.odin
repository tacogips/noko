package httpturns

// Pure decisions of the HTTP turn host (docs/migration/noko-http-turns.md).
//
// Nothing here allocates, performs I/O, reads a clock or calls a callback. The
// production run, the replay package and the proofs use these same procedures.
//
// Overflow: every length is a Go-style int bounded by a constant below and by
// the argument itself. Ports are at most five digits. No arithmetic can wrap.

import "base:runtime"
import "../adapter"
import "../turnprofile"

// Where the endpoint lives. The zero value is Public, the only production mode.
Mode :: enum u8 {
	Public,
	Loopback, // synthetic tests only, selected by the explicit --test-loopback option
}

// How the credential reaches the provider. Never part of a body or a URI.
Auth_Style :: enum u8 {
	Basic, // Authorization: Basic base64(key ":")
	Bearer, // Authorization: Bearer key
	Api_Key, // x-api-key: key
	Goog_Api_Key, // x-goog-api-key: key
}

// One row of the closed provider table.
Endpoint :: struct {
	route:       adapter.Route,
	public_base: string, // the exact approved HTTPS base the pinned driver extends
	path:        string, // the path of public_base, also the loopback base path
	auth:        Auth_Style,
}

// The only public destinations. Anything else is refused before any effect.
endpoint_of :: proc "contextless" (route: adapter.Route) -> (e: Endpoint, ok: bool) {
	#partial switch route {
	case .Cursor_Api:
		return Endpoint{route, "https://api.cursor.com/v0", "/v0", .Basic}, true
	case .OpenAi:
		return Endpoint{route, "https://api.openai.com/v1", "/v1", .Bearer}, true
	case .Anthropic:
		return Endpoint{route, "https://api.anthropic.com/v1", "/v1", .Api_Key}, true
	case .Gemini:
		return Endpoint{route, "https://generativelanguage.googleapis.com/v1beta", "/v1beta", .Goog_Api_Key}, true
	case .OpenRouter:
		return Endpoint{route, "https://openrouter.ai/api/v1", "/api/v1", .Bearer}, true
	}
	return {}, false
}

// The shared pure profile of a route. None for every non-HTTP route. The policy
// package and this host check the same exact base and model grammar through it.
profile_of_route :: proc "contextless" (route: adapter.Route) -> turnprofile.Profile {
	return turnprofile.profile_of(adapter.http_provider_name(route))
}

// The public transport (resolution checked for public unicast addresses,
// connection to the checked address, peer verification before upload and
// interruptible TLS I/O) is not implemented. The stock client dial cannot give
// those controls, so a public turn is refused before any credential read,
// resolution or dial. Flip only together with a reviewed transport.
PUBLIC_TRANSPORT_READY :: false

LOOPBACK_HOST :: "http://127.0.0.1:"

// Fixed non-sensitive credential of a synthetic loopback run. Real keys are
// never accepted in this mode.
LOOPBACK_TOKEN :: "noko-loopback-fixture-key"

MAX_CREDENTIAL_BYTES :: 4096

Verdict :: enum u8 {
	Ok,
	Unknown_Provider,
	Provider_Mismatch,
	Model_Mismatch,
	Model_Invalid,
	Endpoint_Mismatch,
	Endpoint_Invalid,
	Public_Unavailable,
}

// Canonical decimal port 1 through 65535 with no sign, space or leading zero.
@(private)
port_valid :: proc "contextless" (s: string) -> bool {
	if len(s) < 1 || len(s) > 5 || s[0] == '0' {
		return false
	}
	v := 0
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
		v = v * 10 + int(s[i] - '0')
	}
	return v >= 1 && v <= 65535
}

// True only for "http://127.0.0.1:PORT" plus exactly the provider path.
loopback_base_valid :: proc "contextless" (base, path: string) -> bool {
	if len(base) <= len(LOOPBACK_HOST) + len(path) || base[:len(LOOPBACK_HOST)] != LOOPBACK_HOST {
		return false
	}
	rest := base[len(LOOPBACK_HOST):]
	if rest[len(rest) - len(path):] != path {
		return false
	}
	return port_valid(rest[:len(rest) - len(path)])
}

// The admission verdict of one invocation. The request side (provider, model,
// endpoint) and the grant side are compared byte for byte, and nothing is ever
// derived from the prompt, a default or the environment. The first failing
// check decides. Public_Unavailable is returned only for an otherwise valid
// public binding, so malformed input never looks like a policy block.
check_binding :: proc "contextless" (
	route: adapter.Route,
	provider, grant_provider, model, grant_model, endpoint, grant_endpoint: string,
	mode: Mode,
) -> Verdict {
	row, known := endpoint_of(route)
	if !known {
		return .Unknown_Provider
	}
	if provider != adapter.http_provider_name(route) || grant_provider != provider {
		return .Provider_Mismatch
	}
	if !adapter.http_model_valid(route, model) || !adapter.http_model_valid(route, grant_model) {
		return .Model_Invalid
	}
	if model != grant_model {
		return .Model_Mismatch
	}
	if endpoint != grant_endpoint {
		return .Endpoint_Mismatch
	}
	switch mode {
	case .Public:
		if endpoint != row.public_base {
			return .Endpoint_Invalid
		}
		if !PUBLIC_TRANSPORT_READY {
			return .Public_Unavailable
		}
	case .Loopback:
		if !loopback_base_valid(endpoint, row.path) {
			return .Endpoint_Invalid
		}
	}
	return .Ok
}

// One bounded visible ASCII token. No control, space, DEL, non-ASCII byte or
// Basic username delimiter, so it is safe in every header it can reach.
credential_valid :: proc "contextless" (token: []u8) -> bool {
	if len(token) < 1 || len(token) > MAX_CREDENTIAL_BYTES {
		return false
	}
	for b in token {
		if b < 0x21 || b > 0x7e || b == ':' {
			return false
		}
	}
	return true
}

// The first observed fault of one exchange. Only the first is kept.
Latch :: enum u8 {
	None,
	Status, // a non-2xx final status
	Receiver, // the receiver refused delivery (protocol, sink or output limits)
	Cancel,
	Expired, // the absolute deadline
	Connect_Timeout,
	Head_Timeout,
	Idle_Timeout,
	Revoked,
	Other, // dial, TLS, write, framing or disconnect
}

// The one rewrite of the adapter reason (design: HTTP settlement rule). The
// neutral Miko error has no timeout or revoked kind, so a phase or idle timeout
// and a revocation arrive as a transport failure. Rewrite only those, only when
// they were the first fault. Never touch Cancelled, an absolute-deadline
// Timed_Out, Sink_Closed, a status or receiver fault, Output_Exceeded, Tool_Stop
// or a success.
settle_reason :: proc "contextless" (reason: adapter.Reason, first: Latch) -> adapter.Reason {
	#partial switch reason {
	case .Transport_Failed, .Driver_Internal, .Driver_Cancelled, .Protocol_Failed:
		#partial switch first {
		case .Connect_Timeout, .Head_Timeout, .Idle_Timeout:
			return .Timed_Out
		case .Revoked:
			return .Permission_Denied
		}
	}
	return reason
}

// Applies settle_reason to an outcome. Uncertainty, retry advice and cleanup
// facts are preserved unchanged: a rewrite never clears unknown_outcome and
// never sets retry_safe.
settle_http :: proc "contextless" (o: ^adapter.Step_Outcome, first: Latch) {
	context = runtime.default_context()
	r := settle_reason(o.reason, first)
	if r != o.reason {
		o.reason = r
		o.category = adapter.reason_category(r)
	}
}

// The reason of an admission refusal. Both Policy_Blocked and Invalid_Input
// rows stay inside the adapter's table, so the exit codes are the existing ones.
verdict_reason :: proc "contextless" (v: Verdict) -> adapter.Reason {
	switch v {
	case .Ok:
		return .None
	case .Unknown_Provider:
		return .Unsupported_Route
	case .Provider_Mismatch, .Model_Mismatch, .Endpoint_Mismatch:
		return .Authorization_Mismatch
	case .Model_Invalid:
		return .Invalid_Model
	case .Endpoint_Invalid:
		return .Invalid_Driver
	case .Public_Unavailable:
		return .Capability_Blocked
	}
	return .Authorization_Mismatch
}
