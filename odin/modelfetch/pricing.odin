package modelfetch

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:time"
import http "../../vendor/odin-http-client/odin/http"
import mc "../modelconfig"

Quote_Request :: struct {
	route: mc.Route,
	source, listed_source: mc.Source,
	loopback_port: u16,
	model, credential: string,
	start: time.Tick,
	wall_floor: i64, // Unix seconds at admission
	cancel: proc() -> bool,
	// Called synchronously immediately before the first request write.
	recheck: proc(user: rawptr) -> Reason,
	user: rawptr,
}

Quote :: struct {
	source: mc.Source,
	input, output: Rate,
	sha256: [32]u8,
	observed_at: i64,
	expires_at: i64, // zero when the response supplied no expiry
}

quote_source :: proc "contextless" (port: u16) -> mc.Source {
	return .OpenRouter_Api if port == 0 else .Test_Loopback
}

quote_current :: proc(start: time.Tick, q: ^Quote, now: i64) -> Reason {
	if time.tick_since(start) >= TOTAL_LIMIT {return .Timeout}
	if q.observed_at <= 0 || now < q.observed_at || (q.expires_at != 0 && now >= q.expires_at) {
		return .Stale
	}
	return .None
}

@(private)
quote_request_reason :: proc(r: Quote_Request) -> Reason {
	if r.route != .OpenRouter || r.source != .OpenRouter_Api || !mc.source_allowed(r.route, r.source) {
		return .No_Source
	}
	if !mc.source_allowed(r.route, r.listed_source) || r.listed_source != quote_source(r.loopback_port) {
		return .Stale
	}
	if r.credential != "" {return .Credential}
	if !mc.model_ok(r.route, r.model) {return .Bad_Model}
	if r.cancel != nil && r.cancel() {return .Cancelled}
	if r.start._nsec <= 0 || r.start._nsec > max(i64) - i64(TOTAL_LIMIT) {return .Usage}
	elapsed := time.tick_since(r.start)
	if elapsed < 0 || elapsed >= TOTAL_LIMIT {return .Timeout}
	if r.wall_floor <= 0 || time.to_unix_seconds(time.now()) < r.wall_floor {return .Stale}
	return .None
}

// CLI transport. The public source remains gated pending an independently
// corroborated schema for its rate units. Fixture observations use solely the
// explicit loopback port and cannot pass admission as public evidence.
quote :: proc(r: Quote_Request, a: mem.Allocator) -> (Quote, Reason) {
	if why := quote_request_reason(r); why != .None {return {}, why}
	if r.loopback_port == 0 {return {}, .Unconfirmed_Pricing}
	return quote_with(r, http.net_dialer(), a)
}

// External fixture seam. The dialer sees the fixed URI target before it can
// substitute a peer or a test trust store. CLI dispatch never supplies either.
quote_with :: proc(r: Quote_Request, d: http.Dialer, a: mem.Allocator) -> (Quote, Reason) {
	if why := quote_request_reason(r); why != .None {return {}, why}
	if d.dial == nil {return {}, .Connect}
	e, _ := endpoint_of(.OpenRouter_Api)
	base := e.base
	digits: [8]u8
	if r.loopback_port != 0 {
		base = loopback_base(r.loopback_port, digits[:], a)
		if base == "" {return {}, .Memory}
	}
	defer if r.loopback_port != 0 {delete(base, a)}
	uri, err := strings.concatenate({base, e.path}, a)
	if err != nil {return {}, .Memory}
	defer delete(uri, a)

	pricing := Pricing_Transfer{request = r, dialer = d, wall = time.now()}
	t := Transfer{start = r.start, cancel = r.cancel, cap = BODY_CAP, pricing = &pricing}
	t.body.allocator = a
	defer delete(t.body)
	headers := [?]http.Field{
		{"Accept", "application/json"}, {"User-Agent", "noko"},
		{"Accept-Encoding", "identity"}, {"Cache-Control", "no-cache"},
	}
	reason := transfer_http(uri, headers[:], r.loopback_port != 0, {&pricing, pricing_dial}, &t, a)
	if pricing.refusal != .None {return {}, pricing.refusal}
	if r.cancel != nil && r.cancel() {return {}, .Cancelled}
	if reason != .None {return {}, reason}
	completed := time.now()
	if time.diff(pricing.wall, completed) < 0 {return {}, .Stale}
	rates, decoded := decode_pricing(t.body[:], r.model, a)
	if decoded != .None {return {}, decoded}
	result := Quote{source = r.listed_source, input = rates.input, output = rates.output,
		observed_at = time.to_unix_seconds(completed), expires_at = pricing.expires_at}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, t.body[:])
	sha2.final(&hash, result.sha256[:])
	if r.cancel != nil && r.cancel() {return {}, .Cancelled}
	now := time.now()
	if time.diff(completed, now) < 0 {return {}, .Stale}
	if why := quote_current(r.start, &result, time.to_unix_seconds(now)); why != .None {return {}, why}
	return result, .None
}

// The HTTP library owns the framing and idle timers. Cap each transport wait
// at the same absolute deadline so a trickling reply cannot reset that bound.
@(private)
Pricing_Transfer :: struct {
	request: Quote_Request,
	dialer: http.Dialer,
	conn: http.Conn,
	sent: bool,
	refusal: Reason,
	wall: time.Time,
	expires_at: i64,
}

@(private)
pricing_dial :: proc(user: rawptr, target: ^http.Target, limits: http.Limits) -> (http.Conn, http.Error, http.Phase) {
	p := (^Pricing_Transfer)(user)
	l := limits
	remaining := TOTAL_LIMIT - time.tick_since(p.request.start)
	if remaining <= 0 {return {}, .Timeout, .Dial}
	l.connect = min(l.connect, remaining)
	l.request = min(l.request, remaining)
	c, err, phase := p.dialer.dial(p.dialer.user, target, l)
	if err != .None {return {}, err, phase}
	p.conn = c
	return {user = p, read = pricing_read, write = pricing_write, set_timeout = pricing_wait,
		set_deadline = pricing_deadline, fired = pricing_fired, close = pricing_close,
		start = c.start}, .None, phase
}

@(private)
pricing_remaining :: proc(p: ^Pricing_Transfer) -> time.Duration {
	return TOTAL_LIMIT - time.tick_since(p.request.start)
}

@(private)
pricing_stop :: proc(p: ^Pricing_Transfer) -> bool {
	if p.request.cancel != nil && p.request.cancel() {
		p.refusal = .Cancelled
		return true
	}
	return pricing_remaining(p) <= 0
}

@(private)
pricing_read :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
	p := (^Pricing_Transfer)(user)
	if pricing_stop(p) {return 0, .Timeout}
	return p.conn.read(p.conn.user, buf)
}

@(private)
pricing_write :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
	p := (^Pricing_Transfer)(user)
	if pricing_stop(p) {return 0, .Timeout}
	if !p.sent {
		if p.request.recheck != nil {
			p.refusal = p.request.recheck(p.request.user)
			if p.refusal != .None {return 0, .Error}
		}
		if pricing_stop(p) {return 0, .Timeout}
		now := time.now()
		if time.diff(p.wall, now) < 0 {
			p.refusal = .Stale
			return 0, .Error
		}
		p.wall = now
		p.sent = true
	}
	return p.conn.write(p.conn.user, buf)
}

@(private)
pricing_wait :: proc(user: rawptr, wait: time.Duration) -> bool {
	p := (^Pricing_Transfer)(user)
	left := pricing_remaining(p)
	if left <= 0 {return false}
	return p.conn.set_timeout == nil || p.conn.set_timeout(p.conn.user, min(wait, left))
}

@(private)
pricing_deadline :: proc(user: rawptr, deadline: i64) {
	p := (^Pricing_Transfer)(user)
	if p.conn.set_deadline != nil {
		total := p.request.start._nsec + i64(TOTAL_LIMIT)
		p.conn.set_deadline(p.conn.user, min(deadline, total))
	}
}

@(private)
pricing_fired :: proc(user: rawptr) -> bool {
	p := (^Pricing_Transfer)(user)
	return pricing_remaining(p) <= 0 || (p.conn.fired != nil && p.conn.fired(p.conn.user))
}

@(private)
pricing_close :: proc(user: rawptr) {
	p := (^Pricing_Transfer)(user)
	if p.conn.close != nil {p.conn.close(p.conn.user)}
	p.conn = {}
}
