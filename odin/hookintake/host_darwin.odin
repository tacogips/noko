#+build darwin
package hookintake

// Single-request loopback host. It binds the literal IPv4 loopback address,
// accepts one peer, reads one bounded request, runs the verified pipeline and
// writes one empty-bodied reply. It never serves a second request. Everything
// is bounded by one monotonic deadline that starts when serving starts and
// includes the accept wait. Cancellation is polled in every wait.
//
// Order is fixed. Framing and signature checks run before any store access.
// Cancellation is checked before effects and again before admission. The store
// owns commit atomicity. After a commit nothing else is dispatched here.
//
// Ownership. The request buffer lives on the stack and is wiped on every exit.
// The client socket is closed on every exit. The caller owns the listener and
// the registration, and wipes the registration key. serve_once closes the
// listener when it ends without a peer, so queued peers do not wait for the
// caller; the caller's listener_close is then a no-op.

import "base:intrinsics"
import "core:c"
import "core:net"
import "core:sys/posix"
import "core:time"
import es "../eventstore"
import policy "./policy"

LOOPBACK_ADDRESS :: "127.0.0.1"
POLL_SLICE_MS :: 50
MAX_ACCEPT_ERRORS :: 8
REQUEST_BUF_CAP :: policy.MAX_HEADER_BYTES + policy.MAX_BODY_LIMIT + 1

@(private)
stop_flag: u32

// Compile-time seeded defect for a negative control. Empty in production.
@(private)
MUTANT :: #config(HOOKINTAKE_MUTANT, "")

// Async-signal safe. Raises the host stop flag and the store cancellation.
stop_request :: proc "c" () {
	intrinsics.atomic_store(&stop_flag, 1)
	es.request_cancel()
}

// Clears both flags. For tests that run several exchanges in one process.
stop_clear :: proc "contextless" () {
	intrinsics.atomic_store(&stop_flag, 0)
	es.clear_cancel()
}

stop_requested :: proc "contextless" () -> bool {
	return intrinsics.atomic_load(&stop_flag) != 0
}

// Launch limits fixed by the host. Port zero selects an ephemeral port.
Serve_Config :: struct {
	store:         string,
	body_limit:    int,
	skew:          i64,
	deadline_ms:   int,
	key_quota:     i64,
	outcome_quota: i64,
}

serve_config_valid :: proc "contextless" (cfg: Serve_Config) -> bool {
	if len(cfg.store) == 0 || cfg.body_limit < 1 || cfg.body_limit > policy.MAX_BODY_LIMIT {
		return false
	}
	if cfg.skew < 0 || cfg.skew > policy.MAX_SKEW_SECONDS {
		return false
	}
	if cfg.deadline_ms < 1 || cfg.deadline_ms > policy.MAX_EXCHANGE_SECONDS * 1000 {
		return false
	}
	return cfg.key_quota >= 1 && cfg.key_quota <= es.HOOK_QUOTA_MAX && cfg.outcome_quota >= 1 && cfg.outcome_quota <= es.HOOK_QUOTA_MAX
}

// One bound loopback listener. Close it with listener_close.
Listener :: struct {
	sock:          net.TCP_Socket,
	open:          bool,
	port:          int,
	authority:     [MAX_AUTHORITY]u8,
	authority_len: int,
}

// Binds 127.0.0.1 only. The bound endpoint is checked after the bind.
listen :: proc(port: int) -> (l: Listener, ok: bool) {
	if port < 0 || port > 65535 {
		return {}, false
	}
	sock, err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = port}, 4)
	if err != nil {
		return {}, false
	}
	ep, eerr := net.bound_endpoint(sock)
	addr, is4 := ep.address.(net.IP4_Address)
	good := eerr == nil && is4 && addr == net.IP4_Loopback && ep.port >= 1 && ep.port <= 65535 && (port == 0 || ep.port == port)
	if !good || net.set_blocking(sock, false) != nil {
		net.close(sock)
		return {}, false
	}
	l.sock = sock
	l.open = true
	l.port = ep.port
	n := copy(l.authority[:], LOOPBACK_ADDRESS + ":")
	n += format_decimal(l.authority[n:], i64(ep.port))
	l.authority_len = n
	return l, true
}

listener_close :: proc(l: ^Listener) {
	if l.open {
		net.close(l.sock)
		l.open = false
	}
}

// The bound numeric authority. Borrows the listener.
listener_authority :: proc(l: ^Listener) -> string {
	return string(l.authority[:l.authority_len])
}

// What one exchange did. Strings are static and never hold request bytes.
Exchange :: struct {
	status:    u16, // zero when no reply was owed
	slug:      string,
	replied:   bool,
	cancelled: bool,
	expired:   bool,
	dropped:   bool,
	committed: bool,
	dead:      bool,
	has_relay: bool,
	receipt:   i64,
	relay_id:  [HEX_LEN]u8,
	success:   bool,
}

// 200, 202, 204 and 422 are successful exchanges. A dead letter is a durable
// outcome, not a failure.
status_success :: proc "contextless" (status: u16) -> bool {
	return status == 200 || status == 202 || status == 204 || status == 422
}

@(private)
format_decimal :: proc(dst: []u8, v: i64) -> int {
	tmp: [24]u8
	i := len(tmp)
	x := u64(v) if v >= 0 else u64(-(v + 1)) + 1
	for {
		i -= 1
		tmp[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	if v < 0 {
		i -= 1
		tmp[i] = '-'
	}
	return copy(dst, tmp[i:])
}

@(private)
reason_of :: proc "contextless" (status: u16) -> string {
	switch status {
	case 200:
		return "OK"
	case 202:
		return "Accepted"
	case 204:
		return "No Content"
	case 400:
		return "Bad Request"
	case 401:
		return "Unauthorized"
	case 403:
		return "Forbidden"
	case 408:
		return "Request Timeout"
	case 409:
		return "Conflict"
	case 413:
		return "Content Too Large"
	case 422:
		return "Unprocessable Content"
	case 429:
		return "Too Many Requests"
	}
	return "Service Unavailable"
}

@(private)
verdict_slug :: proc "contextless" (v: policy.Admit_Verdict) -> string {
	switch v {
	case .Accept:
		return "accepted"
	case .Dead_Letter:
		return "dead_letter"
	case .Alias:
		return "alias"
	case .Alias_Dead:
		return "alias_dead"
	case .Duplicate:
		return "duplicate"
	case .Duplicate_Dead:
		return "duplicate_dead"
	case .Conflict:
		return "conflict"
	case .Pressure:
		return "pressure"
	case .Exhausted:
		return "exhausted"
	case .Cancel:
		return "cancelled"
	case .Invalid:
		return "invalid"
	}
	return "invalid"
}

@(private)
remaining_ms :: proc(start: time.Tick, limit_ns: i64) -> int {
	left := limit_ns - i64(time.tick_since(start))
	if left <= 0 {
		return 0
	}
	return int((left + 999_999) / 1_000_000)
}

// Trusted Unix seconds sampled now. Unavailable time is reported as not ok.
@(private)
sample_clock :: proc() -> Clock {
	ns := time.to_unix_nanoseconds(time.now())
	if ns <= 0 {
		return {}
	}
	return Clock{now = ns / 1_000_000_000, ok = true}
}

@(private)
sock_fd :: proc(sock: net.TCP_Socket) -> posix.FD {
	return posix.FD(c.int(sock))
}

// One bounded poll slice. failed is true for an error other than a signal.
@(private)
poll_one :: proc(fd: posix.FD, want_out: bool, ms: int) -> (ready: bool, failed: bool) {
	pfd := [1]posix.pollfd{{fd = fd}}
	if want_out {
		pfd[0].events = {.OUT}
	} else {
		pfd[0].events = {.IN}
	}
	r := posix.poll(raw_data(pfd[:]), 1, c.int(ms))
	if r < 0 {
		return false, posix.errno() != .EINTR
	}
	return r > 0 && pfd[0].revents != {}, false
}

// Waits for the one peer. The peer must be the IPv4 loopback address.
@(private)
accept_one :: proc(l: ^Listener, start: time.Tick, limit_ns: i64, ex: ^Exchange) -> (client: net.TCP_Socket, ok: bool) {
	errors := 0
	for {
		if stop_requested() {
			ex.cancelled, ex.slug = true, "cancelled"
			return {}, false
		}
		left := remaining_ms(start, limit_ns)
		if left <= 0 {
			ex.expired, ex.slug = true, "timeout"
			return {}, false
		}
		ready, failed := poll_one(sock_fd(l.sock), false, min(left, POLL_SLICE_MS))
		if failed {
			ex.slug = "transport"
			return {}, false
		}
		if !ready {
			continue
		}
		sock, src, aerr := net.accept_tcp(l.sock)
		if aerr != nil {
			errors += 1
			if errors >= MAX_ACCEPT_ERRORS {
				ex.slug = "transport"
				return {}, false
			}
			continue
		}
		addr, is4 := src.address.(net.IP4_Address)
		if !is4 || addr != net.IP4_Loopback || net.set_blocking(sock, false) != nil {
			net.close(sock)
			ex.slug = "transport"
			return {}, false
		}
		if stop_requested() {
			net.close(sock)
			ex.cancelled, ex.slug = true, "cancelled"
			return {}, false
		}
		return sock, true
	}
}

// Writes one empty-bodied reply within the deadline. A 408 gets one last
// attempt after expiry, without waiting, so the total never exceeds the limit.
@(private)
reply :: proc(client: net.TCP_Socket, status: u16, start: time.Tick, limit_ns: i64) -> bool {
	out: [128]u8
	n := copy(out[:], "HTTP/1.1 ")
	n += format_decimal(out[n:], i64(status))
	n += copy(out[n:], " ")
	n += copy(out[n:], reason_of(status))
	n += copy(out[n:], "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
	sent := 0
	last_try := false
	for sent < n {
		left := remaining_ms(start, limit_ns)
		if left <= 0 {
			if status != 408 || last_try {
				return false
			}
			last_try = true
		} else {
			ready, failed := poll_one(sock_fd(client), true, min(left, POLL_SLICE_MS))
			if failed {
				return false
			}
			if !ready {
				continue
			}
		}
		w, serr := net.send_tcp(client, out[sent:n])
		if serr != nil || w <= 0 {
			return false
		}
		sent += w
	}
	_ = net.shutdown(client, .Send)
	return true
}

// Sends the status and records it. A failed send is a lost reply.
@(private)
finish :: proc(ex: ^Exchange, client: net.TCP_Socket, status: u16, start: time.Tick, limit_ns: i64) {
	ex.status = status
	ex.replied = reply(client, status, start, limit_ns)
	ex.success = ex.replied && status_success(status)
}

// Serves exactly one request. The registration fixes the profile, key and
// binding. The returned Exchange tells the host what to report and which exit
// code to use. Cancellation and transport failure close without a reply.
serve_once :: proc(l: ^Listener, reg: ^Registration, cfg: Serve_Config, allocator := context.allocator) -> (ex: Exchange) {
	ex.slug = "bad_config"
	if l == nil || reg == nil || !l.open || !serve_config_valid(cfg) {
		return
	}
	fcfg := Frame_Config {
		authority  = listener_authority(l),
		body_limit = cfg.body_limit,
	}
	if !frame_config_valid(fcfg) {
		return
	}
	start := time.tick_now()
	limit_ns := i64(cfg.deadline_ms) * 1_000_000

	client, accepted := accept_one(l, start, limit_ns, &ex)
	if !accepted {
		// This host serves one request. Closing the listener resets peers that are
		// still queued, so none of them waits for the caller.
		when MUTANT != "keep_listener" {listener_close(l)}
		return
	}
	defer net.close(client)
	buf: [REQUEST_BUF_CAP]u8
	defer wipe(buf[:])

	filled := 0
	frame: Frame
	for {
		if stop_requested() {
			ex.cancelled, ex.slug = true, "cancelled"
			return
		}
		left := remaining_ms(start, limit_ns)
		if left <= 0 {
			ex.expired, ex.slug = true, "timeout"
			finish(&ex, client, u16(policy.Status.Timeout), start, limit_ns)
			return
		}
		ready, failed := poll_one(sock_fd(client), false, min(left, POLL_SLICE_MS))
		if failed {
			ex.slug = "transport"
			return
		}
		if !ready {
			continue
		}
		n, rerr := net.recv_tcp(client, buf[filled:])
		if rerr != nil {
			ex.slug = "transport"
			return
		}
		if n == 0 {
			ex.slug = "truncated"
			finish(&ex, client, u16(policy.Status.Bad_Request), start, limit_ns)
			return
		}
		filled += n
		fr, ferr := frame_read(buf[:filled], fcfg)
		if ferr != .None {
			ex.slug = error_slug(ferr)
			finish(&ex, client, u16(error_status(ferr)), start, limit_ns)
			return
		}
		if fr.state == .Complete {
			frame = fr
			break
		}
	}
	// Any byte already readable after the declared body is surplus. A second
	// request is never processed.
	if surplus, sfailed := poll_one(sock_fd(client), false, 0); surplus && !sfailed {
		extra, xerr := net.recv_tcp(client, buf[filled:])
		if xerr == nil && extra > 0 {
			ex.slug = "surplus"
			finish(&ex, client, u16(policy.Status.Bad_Request), start, limit_ns)
			return
		}
	}

	head := frame.head
	body := frame_body(buf[:filled], frame)
	rec, oerr := open_record(reg, &head, body, sample_clock(), cfg.skew, stop_requested(), allocator)
	if oerr == .Cancelled {
		ex.cancelled, ex.slug = true, "cancelled"
		return
	}
	if oerr != .None {
		ex.slug = error_slug(oerr)
		finish(&ex, client, u16(error_status(oerr)), start, limit_ns)
		return
	}
	defer record_destroy(&rec)
	// A stop wins over a deadline that passed at the same time.
	if stop_requested() {
		ex.cancelled, ex.slug = true, "cancelled"
		return
	}
	// The signature was checked first. Nothing past the deadline has an effect.
	if remaining_ms(start, limit_ns) <= 0 {
		ex.expired, ex.slug = true, "timeout"
		finish(&ex, client, u16(policy.Status.Timeout), start, limit_ns)
		return
	}

	if rec.drop {
		ex.dropped, ex.slug = true, "dropped"
		finish(&ex, client, u16(policy.Status.Dropped), start, limit_ns)
		return
	}
	if rerr := recheck(&rec, sample_clock(), cfg.skew, stop_requested()); rerr != .None {
		if rerr == .Cancelled {
			ex.cancelled, ex.slug = true, "cancelled"
			return
		}
		ex.slug = error_slug(rerr)
		finish(&ex, client, u16(error_status(rerr)), start, limit_ns)
		return
	}

	req, _ := admit_request(&rec)
	budget := es.Budget{start = start, limit_ns = limit_ns}
	out, serr := store_admit(cfg.store, &req, Limits{key_quota = cfg.key_quota, outcome_quota = cfg.outcome_quota}, stop_requested(), budget)
	if serr == .Cancelled || (serr == .None && out.verdict == .Cancel) {
		ex.cancelled, ex.slug = true, "cancelled"
		return
	}
	status := admission_status(out, serr)
	ex.expired = serr == .Expired
	if serr != .None {
		ex.slug = es.error_slug(serr)
	} else {
		ex.slug = verdict_slug(out.verdict)
		ex.committed = out.committed
		ex.dead = out.dead
		ex.receipt = out.receipt
		if out.receipt > 0 {
			ex.has_relay = true
			ex.relay_id = rec.relay_id
		}
	}
	finish(&ex, client, u16(status), start, limit_ns)
	return
}

// Reads one bounded registration from an inherited descriptor, normally stdin,
// until end of file. The read is bounded by the exchange limit and polls
// cancellation. The scratch buffer is wiped on every exit.
read_registration :: proc(fd: int, want: Binding, allocator := context.allocator) -> (reg: Registration, err: Error) {
	buf: [MAX_REGISTRATION_BYTES + 1]u8
	defer wipe(buf[:])
	start := time.tick_now()
	limit_ns := i64(policy.MAX_EXCHANGE_SECONDS) * 1_000_000_000
	pfd := posix.FD(c.int(fd))
	n := 0
	for {
		if stop_requested() {
			return {}, .Cancelled
		}
		left := remaining_ms(start, limit_ns)
		if left <= 0 {
			return {}, .Bad_Registration
		}
		ready, failed := poll_one(pfd, false, min(left, POLL_SLICE_MS))
		if failed {
			return {}, .Bad_Registration
		}
		if !ready {
			continue
		}
		got := posix.read(pfd, raw_data(buf[n:]), c.size_t(len(buf) - n))
		if got < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return {}, .Bad_Registration
		}
		if got == 0 {
			break
		}
		n += int(got)
		if n > MAX_REGISTRATION_BYTES {
			return {}, .Bad_Registration
		}
	}
	return decode_registration(buf[:n], want, allocator)
}
