package httpturns

// The bounded host transport behind httpturn.Transport.send. One exchange per
// turn: one dial, one POST, no redirect, no retry, no proxy. HTTP encoding,
// framing and decoding stay in the pinned odin-http-client. Vendor JSON, SSE,
// usage and stop semantics stay in Miko. This file only adds the explicit
// endpoint policy, the stop and clock polling in short slices, the phase
// attribution and the first-fault latch.
//
// Ownership. The Exchange lives on the stack of `run` for the whole synchronous
// turn. The request, control and receiver given to `send` expire when it
// returns. Headers that carry the credential live in the Exchange buffers and
// are wiped before `send` returns.

import "core:mem"
import "core:time"
import "../adapter"
import httpturn "../../vendor/miko/httpturn"
import http "../../vendor/odin-http-client/odin/http"

SLICE :: 20 * time.Millisecond
CONNECT_MS :: u64(10_000)
HEAD_MS :: u64(60_000)
IDLE_CAP_MS :: u64(60_000)

// A basic credential is base64(token ":"), 4/3 of 4097 bytes, plus the scheme.
@(private)
AUTH_BUF :: 5632
@(private)
RAW_BUF :: MAX_CREDENTIAL_BYTES + 1

// Optional revocation probe. A nil proc means no external signal.
Revoke :: struct {
	ctx:     rawptr,
	revoked: proc(ctx: rawptr) -> bool,
}

// Separate counts, so a test can tell which stage a denied turn reached.
Counts :: struct {
	sends, dials, writes, heads, chunks: int,
}

@(private)
Wrapped :: struct {
	ex:     ^Exchange,
	inner:  http.Conn,
	budget: time.Duration,
}

@(private)
Exchange :: struct {
	mode:           Mode,
	route:          adapter.Route,
	model:          string, // the granted model, borrowed for the turn
	base:           string, // the approved base, owned by the sealed grant
	authority:      string, // authority of base, a slice of it
	credential:     string, // borrowed; the fixed fixture token in loopback mode
	revoke:         Revoke,
	clock:          adapter.Clock,
	alloc:          mem.Allocator,
	response_cap:   u64,
	control:        httpturn.Control,
	receiver:       httpturn.Receiver,
	counts:         Counts,
	latch:          Latch,
	stop:           httpturn.Stop,
	status:         u16,
	client_err:     http.Error,
	client_phase:   http.Phase,
	possible_write: bool,
	revoke_seen:    bool,
	done:           bool, // the sealed grant is spent: every later poll sees revocation
	wrap:           Wrapped,
	typed:          ^Decision_Exchange,
	auth_buf:       [AUTH_BUF]u8,
	raw_buf:        [RAW_BUF]u8,
}

@(private)
set_latch :: proc(ex: ^Exchange, l: Latch) {
	if ex.latch == .None {
		ex.latch = l
	}
}

@(private)
now_ms :: proc(ex: ^Exchange) -> u64 {
	return ex.clock.now_ms(ex.clock.ctx)
}

@(private)
ms :: proc(v: u64) -> time.Duration {
	return time.Duration(v) * time.Millisecond
}

// Authority of an "http://HOST:PORT/path" base: what the target parser reports.
@(private)
authority_of :: proc(base: string) -> string {
	rest := base
	for i in 0 ..< len(base) {
		if base[i] == ':' && i + 2 < len(base) && base[i + 1] == '/' && base[i + 2] == '/' {
			rest = base[i + 3:]
			break
		}
	}
	for i in 0 ..< len(rest) {
		if rest[i] == '/' {
			return rest[:i]
		}
	}
	return rest
}

// Grant revocation probe handed to Miko. The first observed revocation latches
// and stays: a revoked grant never becomes live again, and a spent grant reads
// as revoked, so nothing can send after the turn.
@(private)
revoked_proc :: proc(ctx: rawptr) -> bool {
	ex := (^Exchange)(ctx)
	if ex.done {
		return true
	}
	if !ex.revoke_seen && ex.revoke.revoked != nil && ex.revoke.revoked(ex.revoke.ctx) {
		ex.revoke_seen = true
	}
	if ex.revoke_seen {
		set_latch(ex, .Revoked)
	}
	return ex.revoke_seen
}

// Polls Miko's stop sources (cancel, then revocation, then the absolute
// deadline, equality expires). True once any is observed. The first one stays.
@(private)
stop_check :: proc(ex: ^Exchange) -> bool {
	st := httpturn.Stop.None
	if ex.typed != nil {
		st = decision_transport_stop(ex.typed, now_ms(ex))
	}
	if st == .None && ex.control.stop != nil {
		st = ex.control.stop(ex.control.ctx)
	}
	if ex.typed != nil && st == .None && ex.stop != .None { return true }
	return latch_transport_stop(ex, st)
}

@(private)
latch_transport_stop :: proc(ex: ^Exchange, st: httpturn.Stop) -> bool {
	switch st {
	case .None:
		return false
	case .Cancelled:
		set_latch(ex, .Cancel)
	case .Expired:
		set_latch(ex, .Expired)
	case .Revoked:
		set_latch(ex, .Revoked)
	}
	if ex.stop == .None {
		ex.stop = st
	}
	return true
}

@(private)
stop_result :: proc(ex: ^Exchange) -> httpturn.Send_Result {
	res := httpturn.Send_Result{end = .Failure, possible_write = ex.possible_write}
	switch ex.stop {
	case .None:
	case .Cancelled:
		res.end = .Cancelled
	case .Expired:
		res.end = .Expired
	case .Revoked:
		res.end = .Revoked
	}
	return res
}

// The request must be exactly what the sealed grant allows.
@(private)
request_matches :: proc(ex: ^Exchange, req: httpturn.Request) -> bool {
	vendor, ok := adapter.http_vendor(ex.route)
	if !ok || req.vendor != vendor || req.provider != adapter.http_provider_name(ex.route) {
		return false
	}
	want := httpturn.Destination.Public
	if ex.mode == .Loopback {
		want = .Loopback
	}
	if req.destination != want || req.base != ex.base || req.media_type != httpturn.JSON_MEDIA_TYPE {
		return false
	}
	if len(req.target) <= len(ex.base) || req.target[:len(ex.base)] != ex.base || req.target[len(ex.base)] != '/' {
		return false
	}
	if (req.protocol_version != "") != (ex.route == .Anthropic) {
		return false
	}
	if ex.route == .Anthropic && req.protocol_version != httpturn.ANTHROPIC_VERSION {
		return false
	}
	return len(req.body) > 0
}

@(private)
B64 :: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

@(private)
b64_encode :: proc(dst: []u8, src: []u8) -> int {
	alphabet: string = B64
	n := 0
	i := 0
	for i + 3 <= len(src) {
		v := u32(src[i]) << 16 | u32(src[i + 1]) << 8 | u32(src[i + 2])
		dst[n] = alphabet[(v >> 18) & 63]
		dst[n + 1] = alphabet[(v >> 12) & 63]
		dst[n + 2] = alphabet[(v >> 6) & 63]
		dst[n + 3] = alphabet[v & 63]
		n += 4
		i += 3
	}
	switch len(src) - i {
	case 1:
		v := u32(src[i]) << 16
		dst[n] = alphabet[(v >> 18) & 63]
		dst[n + 1] = alphabet[(v >> 12) & 63]
		dst[n + 2] = '='
		dst[n + 3] = '='
		n += 4
	case 2:
		v := u32(src[i]) << 16 | u32(src[i + 1]) << 8
		dst[n] = alphabet[(v >> 18) & 63]
		dst[n + 1] = alphabet[(v >> 12) & 63]
		dst[n + 2] = alphabet[(v >> 6) & 63]
		dst[n + 3] = '='
		n += 4
	}
	return n
}

// Header of the sealed credential into the Exchange buffer. The caller wipes it.
@(private)
build_auth :: proc(ex: ^Exchange, style: Auth_Style) -> (name, value: string, ok: bool) {
	token := transmute([]u8)ex.credential
	if !credential_valid(token) {
		return "", "", false
	}
	put :: proc(dst: []u8, at: int, s: string) -> int {
		copy(dst[at:], s)
		return at + len(s)
	}
	buf := ex.auth_buf[:]
	switch style {
	case .Basic:
		copy(ex.raw_buf[:], token)
		ex.raw_buf[len(token)] = ':'
		n := put(buf, 0, "Basic ")
		n += b64_encode(buf[n:], ex.raw_buf[:len(token) + 1])
		return "Authorization", string(buf[:n]), true
	case .Bearer:
		n := put(buf, 0, "Bearer ")
		n = put(buf, n, ex.credential)
		return "Authorization", string(buf[:n]), true
	case .Api_Key:
		n := put(buf, 0, ex.credential)
		return "x-api-key", string(buf[:n]), true
	case .Goog_Api_Key:
		n := put(buf, 0, ex.credential)
		return "x-goog-api-key", string(buf[:n]), true
	}
	return "", "", false
}

@(private)
wipe_secrets :: proc(ex: ^Exchange) {
	_ = mem.zero_explicit(raw_data(ex.auth_buf[:]), len(ex.auth_buf))
	_ = mem.zero_explicit(raw_data(ex.raw_buf[:]), len(ex.raw_buf))
}

// --- interruptible connection --------------------------------------------------

@(private)
wrap_set_timeout :: proc(user: rawptr, d: time.Duration) -> bool {
	w := (^Wrapped)(user)
	w.budget = d
	return true
}

@(private)
wrap_set_deadline :: proc(user: rawptr, deadline: i64) {
	w := (^Wrapped)(user)
	if w.inner.set_deadline != nil {
		w.inner.set_deadline(w.inner.user, deadline)
	}
}

@(private)
wrap_fired :: proc(user: rawptr) -> bool {
	w := (^Wrapped)(user)
	return w.inner.fired != nil && w.inner.fired(w.inner.user)
}

@(private)
wrap_close :: proc(user: rawptr) {
	w := (^Wrapped)(user)
	if w.inner.close != nil {
		w.inner.close(w.inner.user)
		w.inner.close = nil
	}
}

@(private)
wrap_now :: proc(user: rawptr) -> i64 {
	w := (^Wrapped)(user)
	if w.inner.now != nil {
		return w.inner.now(w.inner.user)
	}
	return time.tick_now()._nsec
}

// One operation in slices of at most 20 ms. Stop sources are polled between
// slices, so a signal, a revocation or the deadline is seen within one slice.
@(private)
wrap_read :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
	w := (^Wrapped)(user)
	for {
		if stop_check(w.ex) {
			return 0, .Error
		}
		slice := min(w.budget, SLICE)
		if slice <= 0 {
			slice = time.Microsecond
		}
		if w.inner.set_timeout != nil && !w.inner.set_timeout(w.inner.user, slice) {
			return 0, .Error
		}
		n, st := w.inner.read(w.inner.user, buf)
		if st != .Timeout || n > 0 {
			if w.ex.typed != nil && (stop_check(w.ex) ||
			    (n > 0 && !decision_framing(w.ex.typed, buf[:n]))) {
				set_latch(w.ex, .Other)
				return 0, .Error
			}
			return n, st
		}
		if w.budget <= slice {
			return 0, .Timeout
		}
		w.budget -= slice
	}
}

@(private)
wrap_write :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
	w := (^Wrapped)(user)
	for {
		if stop_check(w.ex) {
			return 0, .Error
		}
		slice := min(w.budget, SLICE)
		if slice <= 0 {
			slice = time.Microsecond
		}
		if w.inner.set_timeout != nil && !w.inner.set_timeout(w.inner.user, slice) {
			return 0, .Error
		}
		// Conservative: from here on a request byte may reach the peer.
		w.ex.possible_write = true
		w.ex.counts.writes += 1
		n, st := w.inner.write(w.inner.user, buf)
		if n > 0 && st == .Timeout {
			return n, .Ok
		}
		if st != .Timeout {
			return n, st
		}
		if w.budget <= slice {
			return 0, .Timeout
		}
		w.budget -= slice
	}
}

// --- dial ---------------------------------------------------------------------

// The only dial. The parsed target is matched again against the sealed base, a
// plain connection needs a literal loopback address and the client rechecks the
// connected peer. A denied turn never reaches the socket.
@(private)
dial_proc :: proc(user: rawptr, t: ^http.Target, l: http.Limits) -> (http.Conn, http.Error, http.Phase) {
	ex := (^Exchange)(user)
	if ex.mode != .Loopback || t.tls || !t.loopback || t.kind == .Dns || t.authority != ex.authority {
		set_latch(ex, .Other)
		return {}, .Policy_Denied, .Dial
	}
	if ex.typed != nil && (t.origin != ex.typed.origin || !decision_live(ex.typed) || ex.counts.dials != 0) {
		set_latch(ex, .Other)
		return {}, .Policy_Denied, .Dial
	}
	if stop_check(ex) {
		return {}, .Cancelled, .Dial
	}
	ex.counts.dials += 1
	inner: http.Conn
	err: http.Error
	phase: http.Phase
	if ex.typed != nil {
		inner, err, phase = decision_dial(ex.typed, t, l)
	} else {
		inner, err, phase = http.net_dial(nil, t, l)
	}
	if err != .None {
		return {}, err, phase
	}
	ex.wrap = Wrapped{ex = ex, inner = inner}
	conn := http.Conn {
		user         = &ex.wrap,
		read         = wrap_read,
		write        = wrap_write,
		set_timeout  = wrap_set_timeout,
		set_deadline = wrap_set_deadline,
		fired        = wrap_fired,
		close        = wrap_close,
		now          = wrap_now,
		start        = inner.start,
	}
	return conn, .None, phase
}

// --- receive ------------------------------------------------------------------

// One final head, before any byte. Non-2xx is refused with its status kept and
// no body is read. 2xx streams into Miko with the resolved response cap.
@(private)
decide_proc :: proc(user: rawptr, head: ^http.Head) -> http.Decision {
	ex := (^Exchange)(user)
	ex.counts.heads += 1
	status := u16(0)
	if head.status > 0 && head.status <= 65535 {
		status = u16(head.status)
	}
	ex.status = status
	if ex.typed != nil {
		if stop_check(ex) || ex.counts.heads != 1 {
			return http.Decision{action = .Reject}
		}
		if status != 200 {
			set_latch(ex, .Status)
			_ = ex.receiver.head(ex.receiver.ctx, status)
			return http.Decision{action = .Reject}
		}
	}
	if ex.receiver.head == nil || !ex.receiver.head(ex.receiver.ctx, status) {
		if status < 200 || status >= 300 {
			set_latch(ex, .Status)
		} else {
			set_latch(ex, .Receiver)
		}
		return http.Decision{action = .Reject}
	}
	return http.Decision{action = .Stream, limit = ex.response_cap, stream = stream_proc}
}

@(private)
stream_proc :: proc(user: rawptr, data: []u8) -> http.Stream_Action {
	ex := (^Exchange)(user)
	ex.counts.chunks += 1
	if ex.typed != nil {
		if stop_check(ex) || !decision_receive(ex.typed, data) {
			set_latch(ex, .Receiver)
			return .Stop
		}
	}
	if ex.receiver.bytes == nil || !ex.receiver.bytes(ex.receiver.ctx, data) {
		set_latch(ex, .Receiver)
		return .Stop
	}
	return .Continue
}

// Maps the client result onto how send ended. A zero committed count proves
// nothing about upload, so possible_write is cleared only when no write was
// attempted and the failure came before the connection existed.
@(private)
finish :: proc(ex: ^Exchange, fail: http.Failure) -> httpturn.Send_Result {
	ex.client_err = fail.err
	ex.client_phase = fail.phase
	if fail.err == .None {
		return httpturn.Send_Result{end = .Eof, possible_write = ex.possible_write}
	}
	switch fail.phase {
	case .Send, .Head, .Body, .Done:
		ex.possible_write = true
	case .Validate, .Dial, .Handshake:
	}
	if ex.stop == .None && ex.latch == .None && fail.err == .Timeout {
		now := now_ms(ex)
		if ex.typed != nil && latch_transport_stop(ex, decision_transport_stop(ex.typed, now)) {
			return stop_result(ex)
		}
		if now >= ex.control.deadline_ms {
			set_latch(ex, .Expired)
			ex.stop = .Expired
		} else {
			switch fail.phase {
			case .Validate, .Dial, .Handshake:
				set_latch(ex, .Connect_Timeout)
			case .Send, .Head, .Done:
				set_latch(ex, .Head_Timeout)
			case .Body:
				set_latch(ex, .Idle_Timeout)
			}
		}
	}
	set_latch(ex, .Other)
	return stop_result(ex)
}

// httpturn.Transport.send. At most one call serves a turn.
@(private)
send_proc :: proc(ctx: rawptr, req: httpturn.Request, control: httpturn.Control, rcv: httpturn.Receiver) -> httpturn.Send_Result {
	ex := (^Exchange)(ctx)
	ex.counts.sends += 1
	if ex.counts.sends != 1 || ex.done {
		return httpturn.Send_Result{end = .Failure}
	}
	defer wipe_secrets(ex)
	ex.control = control
	ex.receiver = rcv
	row, known := endpoint_of(ex.route)
	if !known || ex.clock.now_ms == nil || control.stop == nil || !request_matches(ex, req) {
		set_latch(ex, .Other)
		return httpturn.Send_Result{end = .Failure}
	}
	// No installed public transport: refuse before any credential use.
	if ex.mode != .Loopback && !public_installed() {
		set_latch(ex, .Other)
		return httpturn.Send_Result{end = .Failure}
	}
	if stop_check(ex) {
		return stop_result(ex)
	}
	return perform_exchange(ex, req.target, req.media_type, req.protocol_version, req.body, row.auth)
}

@(private)
perform_exchange :: proc(ex: ^Exchange, target, media_type, protocol_version: string, body: []u8, auth: Auth_Style) -> httpturn.Send_Result {
	name, value, auth_ok := build_auth(ex, auth)
	if !auth_ok {
		set_latch(ex, .Other)
		return httpturn.Send_Result{end = .Failure}
	}
	now := now_ms(ex)
	if ex.typed != nil && latch_transport_stop(ex, decision_transport_stop(ex.typed, now)) {
		return stop_result(ex)
	}
	if now >= ex.control.deadline_ms {
		set_latch(ex, .Expired)
		ex.stop = .Expired
		return stop_result(ex)
	}
	remaining := ex.control.deadline_ms - now
	idle := ex.control.idle_ms
	if idle == 0 || idle > IDLE_CAP_MS {
		idle = IDLE_CAP_MS
	}
	limits := http.Limits {
		max_upload   = u64(len(body)),
		max_response = ex.response_cap,
		max_error    = 0,
		max_meta     = http.DEFAULT_META_CAP,
		connect      = ms(min(CONNECT_MS, remaining)),
		request      = ms(min(HEAD_MS, remaining)),
		idle         = ms(min(idle, remaining)),
	}
	headers: [3]http.Field
	n := 0
	headers[n] = http.Field{"Content-Type", media_type}
	n += 1
	headers[n] = http.Field{name, value}
	n += 1
	if protocol_version != "" {
		headers[n] = http.Field{"anthropic-version", protocol_version}
		n += 1
	}
	hreq := http.new_request(.POST, target, headers[:n], body)
	hreq.allow_plain = ex.mode == .Loopback
	hreq.limits = limits
	hreq.decide = decide_proc
	hreq.user = ex
	if ex.mode == .Public {
		if ex.typed != nil { return send_public_decision(ex, hreq) }
		return finish(ex, send_public(ex, hreq))
	}
	resp, fail := http.perform_with(hreq, http.Dialer{user = ex, dial = dial_proc}, ex.alloc)
	if fail.err == .None {
		http.response_destroy(&resp)
	}
	if ex.typed != nil {
		if stop_check(ex) { return stop_result(ex) }
		if fail.err == .None && (!ex.typed.framed || !ex.typed.closed ||
		    !ex.typed.peer_eof || ex.latch != .None) {
			set_latch(ex, .Other)
			return stop_result(ex)
		}
	}
	return finish(ex, fail)
}
