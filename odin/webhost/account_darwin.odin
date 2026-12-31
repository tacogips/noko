#+build darwin
package webhost

import "core:mem"
import "core:net"
import "core:sys/posix"
import "core:time"
import "../../vendor/odin-graphql/graphql/transport"
import lw "../localweb"
import wl "../webauth/local"

// Explicit public-only account launch. Strings are borrowed until serve returns.
// An inactive mount must be completely empty.
Account_Mount :: struct {
	enabled: bool,
	root, origin, raw_port: string,
	document: Browser_Document,
}

@(private)
Account_Host :: struct {
	guard: lw.Account_Guard,
	auth: wl.Account_Preflight,
	custody: Account_Custody,
	control: Control,
	document: Browser_Document,
	allocator: mem.Allocator,
	record: []u8, // borrows serve_account's record buffer
}

@(private)
serve_account :: proc(home, profile: string, requested: u16, announce: Announce_Proc,
                     allocator: mem.Allocator, mount: Account_Mount, conflicts: lw.Account_Mounts) -> Serve_Error {
	host: Account_Host
	host.guard = lw.account_init()
	if lw.account_parse(&host.guard, .candidate, mount.raw_port, mount.origin) != .parsed ||
	   host.guard.port != requested || profile != "default" || announce == nil {return .State}
	if lw.account_mount(&host.guard, conflicts) != .mounted_public_only {return .State}
	if !serve_stop_arm() {return .State}

	host.allocator, host.document = allocator, mount.document
	account_custody_init(&host.custody, home)
	control_reset(&host.control)
	token: [lw.TOKEN_BYTES]u8
	record: [lw.RECORD_BUF]u8
	defer {
		mem.zero_explicit(raw_data(token[:]), len(token))
		mem.zero_explicit(raw_data(record[:]), len(record))
	}
	result := account_start(&host, mount, &token, record[:], announce)
	// account_start owns drain, publication withdrawal and listener release
	// once a listener or publication exists. These descriptors span that work.
	if !account_custody_close(&host.custody) && result == .None {result = .Cleanup}
	if host.auth.held && wl.account_preflight_close(&host.auth) != .None && result == .None {result = .Cleanup}
	return result
}

@(private)
account_start :: proc(host: ^Account_Host, mount: Account_Mount, token: ^[lw.TOKEN_BYTES]u8,
                      record_buf: []u8, announce: Announce_Proc) -> Serve_Error {
	if wl.account_preflight_open(&host.auth, mount.root, mount.origin, host.allocator) != .None ||
	   wl.account_preflight_origin(&host.auth) != mount.origin ||
	   !account_home_disjoint(&host.custody, &host.auth) {
		_ = lw.account_preflight(&host.guard, .refused)
		return .Auth
	}
	preflight := lw.Account_Preflight.absent
	if host.auth.image.present {preflight = .existing}
	if host.custody.state_missing {preflight = .home_initially_absent}
	_ = lw.account_preflight(&host.guard, preflight)
	if serve_stopping() {
		_ = lw.account_bind(&host.guard, .none)
		return .Bind
	}

	listener, port, err := transport.listen(int(host.guard.port))
	if err != nil {
		_ = lw.account_bind(&host.guard, .listen_error)
		return .Bind
	}
	observed := account_listener(listener, port)
	result := Serve_Error.Bind
	if lw.account_bind(&host.guard, observed, u16(port) if observed == .exact else 0) == .bound {
		result = account_elect_and_serve(host, listener, token, record_buf, announce)
	}
	_ = lw.account_stop(&host.guard)
	_ = lw.account_drain(&host.guard)
	if !account_control_close(&host.control) && result == .None {result = .Cleanup}
	_ = lw.account_close_control(&host.guard)
	if !account_withdraw(host) && result == .None {result = .Cleanup}
	transport.close_listener(listener)
	if lw.account_release(&host.guard) == .exit_1 && result == .None {result = .Cleanup}
	return result
}

@(private)
account_listener :: proc(listener: net.TCP_Socket, port: int) -> lw.Account_Listener {
	endpoint, err := net.bound_endpoint(listener)
	if err != nil {return .endpoint_error}
	address, is_v4 := endpoint.address.(net.IP4_Address)
	if !is_v4 {return .wrong_family}
	if address != net.IP4_Loopback {return .wrong_address}
	if port < 1 || port > 65535 || int(endpoint.port) != port {return .wrong_port}
	if net.set_blocking(listener, false) != nil {return .nonblocking_error}
	return .exact
}

@(private)
account_elect_and_serve :: proc(host: ^Account_Host, listener: net.TCP_Socket,
                               token: ^[lw.TOKEN_BYTES]u8, record_buf: []u8, announce: Announce_Proc) -> Serve_Error {
	if !mint_token(token) {
		_ = lw.account_elect(&host.guard, .refused)
		return .Entropy
	}
	host.record = transmute([]u8)lw.render_record(record_buf, int(posix.getpid()), host.guard.port, string(token^[:]))
	if serve_stopping() || wl.account_preflight_revalidate(&host.auth, host.allocator) != .None ||
	   !account_open_state(&host.custody, &host.auth) ||
	   !control_open(&host.control, host.custody.state, "default", isolated = true) ||
	   !account_pin_control(&host.custody, &host.control) {
		_ = account_control_close(&host.control)
		_ = lw.account_elect(&host.guard, .refused)
		return .Control
	}
	host.control.state, host.control.record, host.control.profile = host.custody.state, host.record, "default"
	_ = lw.account_elect(&host.guard, .acquired)
	if !account_publish_record(host) {return .Publish}
	if !account_ready(host, announce) {return .Announce}
	return account_serve_loop(host, listener)
}

@(private)
account_publish_record :: proc(host: ^Account_Host) -> bool {
	if !account_home_current(&host.custody) ||
	   !account_entry_matches(host.custody.home_fd, STATE_DIR, host.custody.state, MODE_DIR_PRIVATE) {
		_ = lw.account_pins(&host.guard, {.state_directory})
		_ = lw.account_publish(&host.guard, .lock_error)
		return false
	}
	host.custody.lock = open_state_lock(host.custody.state)
	lock := account_try_lock(host)
	defer if lock == .checked {account_unlock(host)}

	outcome := lw.Account_Publish.lock_error
	if lock == .failed {_ = lw.account_pins(&host.guard, {.publication_lock})}
	if lock == .checked {
		account_sample(host, true)
		outcome = .write_error
		if lw.account_publish_allowed(host.guard) && !serve_stopping() &&
		   account_create_record(host) {outcome = .commit}
	}
	return lw.account_publish(&host.guard, outcome) == .published
}

@(private)
account_ready :: proc(host: ^Account_Host, announce: Announce_Proc) -> bool {
	lock := account_try_lock(host)
	defer if lock == .checked {account_unlock(host)}
	sent := false
	if lock == .failed {_ = lw.account_pins(&host.guard, {.publication_lock})}
	if lock == .checked {
		account_sample(host, true)
		if lw.account_announce_allowed(host.guard) && !serve_stopping() {
			line: [64]u8
			sent = announce(readiness_line(line[:], host.guard.port))
		}
	}
	return lw.account_announce(&host.guard, .sent if sent else .write_error) == .ready_numeric
}

@(private)
account_observe_cut :: proc(host: ^Account_Host, observer: lw.Account_Observer, lock: Account_Lock_State) -> lw.Account_Result {
	if lock == .failed {
		_ = lw.account_pins(&host.guard, {.publication_lock})
	} else {
		account_sample(host, lock == .checked)
	}
	if serve_stopping() {
		_ = lw.account_stop(&host.guard)
		return .stopping
	}
	return lw.account_observe(&host.guard, observer, .busy if lock == .busy else .checked)
}

@(private)
account_serve_loop :: proc(host: ^Account_Host, listener: net.TCP_Socket) -> Serve_Error {
	for !serve_stopping() && host.guard.phase == .live {
		lock := account_try_lock(host)
		_ = account_observe_cut(host, .poll, lock)
		if lock == .checked {account_unlock(host)}
		if host.guard.phase == .live {time.sleep(BACKOFF)}
	}
	return .None
}
