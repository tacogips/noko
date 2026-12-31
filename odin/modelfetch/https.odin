package modelfetch

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:time"
import http "../../vendor/odin-http-client/odin/http"
import mc "../modelconfig"

// Divides every time limit in a separate test binary. Production builds use 1.
TIME_DIVISOR :: #config(MODELFETCH_TIME_DIVISOR, 1)

CONNECT_LIMIT :: 10 * time.Second / TIME_DIVISOR
HEAD_LIMIT :: 20 * time.Second / TIME_DIVISOR
IDLE_LIMIT :: 10 * time.Second / TIME_DIVISOR
TOTAL_LIMIT :: 60 * time.Second / TIME_DIVISOR

KEY_MAX :: 4096

@(private)
Transfer :: struct {
	body:    [dynamic]u8,
	start:   time.Tick,
	cancel:  proc() -> bool,
	cap:     int,
	why:     Reason,
	pricing: ^Pricing_Transfer, // nil for ordinary list refresh
}

// Wipes every block on release, so no request head keeps a key in freed memory.
@(private)
wiping_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	backing := (^mem.Allocator)(data)^
	#partial switch mode {
	case .Free:
		if old_memory != nil && old_size > 0 {
			mem.zero_explicit(old_memory, old_size)
		}
	case .Resize, .Resize_Non_Zeroed:
		out, err := backing.procedure(backing.data, .Alloc, size, alignment, nil, 0, loc)
		if err != nil {
			return nil, err
		}
		if old_memory != nil && old_size > 0 {
			copy(out, mem.byte_slice(old_memory, old_size))
			mem.zero_explicit(old_memory, old_size)
			_, _ = backing.procedure(backing.data, .Free, 0, alignment, old_memory, old_size, loc)
		}
		return out, nil
	}
	return backing.procedure(backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private)
header_value :: proc(head: ^http.Head, name: string) -> (value: string, count: int) {
	for f in head.fields {
		if strings.equal_fold(f.name, name) {
			value = strings.trim_space(f.value)
			count += 1
		}
	}
	return
}

@(private)
on_head :: proc(user: rawptr, head: ^http.Head) -> http.Decision {
	t := (^Transfer)(user)
	switch {
	case head.status >= 300 && head.status < 400:
		t.why = .Redirect
	case head.status != 200:
		t.why = .Status
	}
	if t.why == .None {
		kind, kinds := header_value(head, "content-type")
		if semi := strings.index_byte(kind, ';'); semi >= 0 {
			kind = strings.trim_space(kind[:semi])
		}
		encoding, encodings := header_value(head, "content-encoding")
		switch {
		case kinds != 1 || !strings.equal_fold(kind, "application/json"):
			t.why = .Content_Type
		case encodings > 1 || (encodings == 1 && !strings.equal_fold(encoding, "identity")):
			t.why = .Malformed
		}
	}
	if t.why == .None && t.pricing != nil {
		t.why = pricing_head(t.pricing, head)
	}
	if t.why != .None {
		return {action = .Reject}
	}
	return {action = .Stream, limit = u64(t.cap), stream = on_body}
}

@(private)
on_body :: proc(user: rawptr, data: []u8) -> http.Stream_Action {
	t := (^Transfer)(user)
	switch {
	case t.cancel != nil && t.cancel():
		t.why = .Cancelled
	case time.tick_since(t.start) > TOTAL_LIMIT:
		t.why = .Timeout
	case len(data) > t.cap - len(t.body):
		t.why = .Too_Large
	case:
		if _, err := append(&t.body, ..data); err != nil {
			t.why = .Memory
		}
	}
	return .Continue if t.why == .None else .Stop
}

@(private)
key_ok :: proc(key: string) -> bool {
	if len(key) == 0 || len(key) > KEY_MAX {
		return false
	}
	for i in 0 ..< len(key) {
		if key[i] < 0x21 || key[i] > 0x7e {
			return false
		}
	}
	return true
}

// One GET of `base` plus the source's path through `d`. No redirect, retry or
// proxy. The dialer is the only injection point, for the TLS fixtures.
fetch_with :: proc(r: Request, base: string, d: http.Dialer, a: mem.Allocator) -> (mc.Listing, Reason) {
	e, known := endpoint_of(r.source)
	if !known || !mc.source_allowed(r.route, r.source) {
		return {}, .No_Source
	}
	if e.keyed && !key_ok(r.credential) {
		return {}, .Credential
	}
	if !e.keyed && len(r.credential) != 0 {
		return {}, .Usage
	}
	if r.cancel != nil && r.cancel() {
		return {}, .Cancelled
	}

	backing := a
	wiping := mem.Allocator{procedure = wiping_proc, data = &backing}

	uri, uri_err := strings.concatenate({base, e.path}, a)
	if uri_err != nil {
		return {}, .Memory
	}
	defer delete(uri, a)

	headers: [4]http.Field
	headers[0] = {"Accept", "application/json"}
	headers[1] = {"User-Agent", "noko"}
	n := 2
	bearer: string
	defer if len(bearer) != 0 {
		mem.zero_explicit(raw_data(bearer), len(bearer))
		delete(bearer, a)
	}
	#partial switch r.source {
	case .Anthropic_Api, .OpenAI_Api:
		joined, err := strings.concatenate({"Bearer ", r.credential}, a)
		if err != nil {
			return {}, .Memory
		}
		bearer = joined
		headers[n] = {"Authorization", bearer}
		n += 1
		if r.source == .Anthropic_Api {
			headers[n] = {"anthropic-version", "2026-10-21"}
			n += 1
		}
	case .Gemini_Api:
		headers[n] = {"x-goog-api-key", r.credential}
		n += 1
	}

	t := Transfer{
		start  = time.tick_now(),
		cancel = r.cancel,
		cap    = MODELS_DEV_CAP if r.source == .Models_Dev else BODY_CAP,
	}
	t.body.allocator = a
	defer delete(t.body)
	if why := transfer_http(uri, headers[:n], strings.has_prefix(base, "http://127.0.0.1:"), d, &t, wiping); why != .None {
		return {}, why
	}
	listing, why := decode(r.route, r.source, t.body[:], a)
	if why != .None {
		return {}, why
	}
	listing.at = r.now
	return listing, .None
}

// The caller owns the accumulated body and its allocator.
@(private)
transfer_http :: proc(uri: string, headers: []http.Field, allow_plain: bool, d: http.Dialer,
	t: ^Transfer, allocator: mem.Allocator) -> Reason {
	req := http.new_request(.GET, uri, headers)
	req.allow_plain = allow_plain
	req.limits.max_response = u64(t.cap)
	req.limits.max_error = ERROR_CAP
	req.limits.connect = CONNECT_LIMIT
	req.limits.request = HEAD_LIMIT
	req.limits.idle = IDLE_LIMIT
	req.decide = on_head
	req.user = t

	response, failure := http.perform_with(req, d, allocator)
	defer http.response_destroy(&response)

	if t.why != .None {
		return t.why
	}
	switch failure.err {
	case .None:
	case .Invalid_Input, .Policy_Denied: return .Usage
	case .Resolution: return .Resolve
	case .Connect: return .Connect
	case .Tls_Validation, .Tls_Protocol: return .Tls
	case .Timeout: return .Timeout
	case .Socket_Io, .Truncated, .Length_Mismatch: return .Truncated
	case .Invalid_Framing, .Unsupported_Framing, .File_Io: return .Malformed
	case .Limit: return .Too_Large
	case .Head_Rejected: return .Status
	case .Allocation: return .Memory
	case .Cancelled: return .Cancelled
	}
	if time.tick_since(t.start) > TOTAL_LIMIT {
		return .Timeout
	}
	return .None
}

// Fetch the list of one source. A nonzero loopback port sends the same request
// to 127.0.0.1 without TLS, with a fixture token in place of any key, and marks
// the result as a test list.
fetch :: proc(r: Request, a: mem.Allocator) -> (mc.Listing, Reason) {
	if !mc.source_allowed(r.route, r.source) {
		return {}, .No_Source
	}
	if r.source == .Codex_App_Server {
		if len(r.credential) != 0 || r.loopback_port != 0 {
			return {}, .Usage
		}
		return codex_fetch(r, a)
	}
	e, known := endpoint_of(r.source)
	if !known {
		return {}, .No_Source
	}
	if r.loopback_port == 0 {
		return fetch_with(r, e.base, http.net_dialer(), a)
	}
	// A real key never travels over the plain path.
	if len(r.credential) != 0 {
		return {}, .Usage
	}
	local := r
	local.credential = LOOPBACK_TOKEN if e.keyed else ""
	digits: [8]u8
	base := loopback_base(r.loopback_port, digits[:], a)
	if base == "" {
		return {}, .Memory
	}
	defer delete(base, a)
	listing, why := fetch_with(local, base, http.net_dialer(), a)
	if why == .None {
		listing.source = .Test_Loopback
	}
	return listing, why
}

@(private)
loopback_base :: proc(port: u16, digits: []u8, a: mem.Allocator) -> string {
	text := strconv.write_uint(digits, u64(port), 10)
	out, err := strings.concatenate({"http://127.0.0.1:", text}, a)
	return out if err == nil else ""
}
