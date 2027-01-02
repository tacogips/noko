#+test
#+build darwin
package upgrade_owner

import "core:c"
import "core:net"
import "core:sys/posix"
import "core:testing"
import "core:time"
import transport "../../../odin/connectors/transport"

// Readiness, rather than a delay, drives each operation. The deadline only
// prevents a broken fixture or a regression from hanging the test runner.
ready :: proc(fd: posix.FD, events: posix.Poll_Event) -> bool {
	start := time.tick_now()
	for {
		left := 10 * time.Second - time.tick_since(start)
		if left <= 0 do return false
		p := posix.pollfd{fd = fd, events = events}
		n := posix.poll(&p, 1, c.int(max(1, left / time.Millisecond)))
		if n < 0 && posix.errno() == .EINTR do continue
		return n == 1 && p.revents & events != {}
	}
}

// On success the caller owns both connected, nonblocking TCP descriptors.
loopback_pair :: proc(t: ^testing.T) -> (posix.FD, posix.FD, bool) {
	listener, listen_err := net.listen_tcp({address = net.IP4_Loopback, port = 0}, 1)
	if !testing.expect(t, listen_err == nil, "listen on IPv4 loopback") do return -1, -1, false
	defer testing.expect_value(t, posix.close(posix.FD(listener)), posix.result.OK)
	bound, bound_err := net.bound_endpoint(listener)
	if !testing.expect(t, bound_err == nil && bound.port > 0 && bound.port <= 65535 &&
	                   net.set_blocking(listener, false) == nil, "local listener") {
		return -1, -1, false
	}

	fd := posix.socket(.INET, .STREAM, posix.Protocol(0))
	if !testing.expect(t, fd >= 0, "TCP socket") do return -1, -1, false
	published := false
	defer if !published { testing.expect_value(t, posix.close(fd), posix.result.OK) }
	if !testing.expect(t, net.set_blocking(net.TCP_Socket(fd), false) == nil) do return -1, -1, false
	addr := posix.sockaddr_in{
		sin_len = size_of(posix.sockaddr_in), sin_family = .INET,
		sin_port = u16be(bound.port), sin_addr = transmute(posix.in_addr)[4]u8{127, 0, 0, 1},
	}
	if posix.connect(fd, (^posix.sockaddr)(&addr), size_of(addr)) != .OK {
		err := posix.errno()
		if !testing.expect(t, err == .EINPROGRESS || err == .EINTR, "start loopback dial") do return -1, -1, false
		if !testing.expect(t, ready(fd, {.OUT}), "finish loopback dial") do return -1, -1, false
		status: c.int
		length := posix.socklen_t(size_of(status))
		if !testing.expect(t, posix.getsockopt(fd, posix.SOL_SOCKET, .ERROR, &status, &length) == .OK &&
		                   status == 0, "connect status") {
			return -1, -1, false
		}
	}

	if !testing.expect(t, ready(posix.FD(listener), {.IN}), "loopback connection queued") do return -1, -1, false
	peer, _, accept_err := net.accept_tcp(listener)
	if !testing.expect(t, accept_err == nil, "accept loopback connection") do return -1, -1, false
	defer if !published { testing.expect_value(t, posix.close(posix.FD(peer)), posix.result.OK) }
	if !testing.expect(t, net.set_blocking(peer, false) == nil) do return -1, -1, false
	published = true
	return fd, posix.FD(peer), true
}

expect_byte :: proc(t: ^testing.T, sender, receiver: posix.FD, wanted: u8, loc := #caller_location) {
	payload := wanted
	if !testing.expect(t, posix.send(sender, &payload, 1, {.NOSIGNAL}) == 1, "send on owned stream", loc = loc) do return
	if !testing.expect(t, ready(receiver, {.IN}), "owned stream readable", loc = loc) do return
	payload = 0
	if !testing.expect(t, posix.recv(receiver, &payload, 1, {}) == 1, "receive on owned stream", loc = loc) do return
	testing.expect_value(t, payload, wanted, loc = loc)
}

expect_cleared :: proc(t: ^testing.T, stream: ^transport.Upgrade, loc := #caller_location) {
	testing.expect(t, stream.conn.close == nil && stream.conn.user == nil, "connection cleared", loc = loc)
	testing.expect_value(t, stream.socket, net.TCP_Socket(0), loc = loc)
	testing.expect(t, stream.admission.allowed == nil && stream.admission.ctx == nil, "admission released", loc = loc)
}

Close_Probe :: struct {
	fd: posix.FD,
	calls: int,
	open_at_close, read_shutdown, write_shutdown, closed: bool,
}

observe_close :: proc(user: rawptr) {
	probe := (^Close_Probe)(user)
	probe.calls += 1
	if probe.calls != 1 do return
	probe.open_at_close = posix.fcntl(probe.fd, .GETFD) >= 0
	if !probe.open_at_close do return
	// The idle peer still owns its end. On the open local descriptor, EOF
	// and EPIPE distinguish SHUT_RDWR from merely calling this owner close.
	payload: u8
	probe.read_shutdown = posix.recv(probe.fd, &payload, 1, {}) == 0
	probe.write_shutdown = posix.send(probe.fd, &payload, 1, {.NOSIGNAL}) == -1 && posix.errno() == .EPIPE
	probe.closed = posix.close(probe.fd) == .OK
}

@(test)
shutdown_precedes_owner_close_and_reuse_survives :: proc(t: ^testing.T) {
	// Prepare the independent replacement before releasing the tested slot.
	replacement, replacement_peer, replacement_ok := loopback_pair(t)
	if !replacement_ok do return
	defer testing.expect_value(t, posix.close(replacement), posix.result.OK)
	defer testing.expect_value(t, posix.close(replacement_peer), posix.result.OK)
	fd, peer, original_ok := loopback_pair(t)
	if !original_ok do return
	defer testing.expect_value(t, posix.close(peer), posix.result.OK)
	probe := Close_Probe{fd = fd}
	defer if probe.calls == 0 { testing.expect_value(t, posix.close(fd), posix.result.OK) }
	expect_byte(t, fd, peer, 'X')
	expect_byte(t, peer, fd, 'Y')

	// The probe owns fd. Upgrade has only a borrow for shutdown. No TLS
	// worker is installed in this control, and the peer stays open and idle.
	stream := transport.Upgrade{conn = {user = &probe, close = observe_close}, socket = net.TCP_Socket(fd)}
	transport.upgrade_close(&stream)
	testing.expect_value(t, probe.calls, 1)
	testing.expect(t, probe.open_at_close, "borrow was still open at owning callback")
	testing.expect(t, probe.read_shutdown && probe.write_shutdown, "both directions shut down before owning close")
	if !testing.expect(t, probe.closed, "owner closed the original descriptor") do return
	expect_cleared(t, &stream)
	flags := posix.fcntl(fd, .GETFD)
	if !testing.expect(t, flags == -1 && posix.errno() == .EBADF, "original descriptor is vacant") do return

	// Run serially. F_DUPFD_CLOEXEC fills the free slot without overwriting
	// any live descriptor. An occupied slot fails the identity assertion.
	reused := posix.FD(posix.fcntl(replacement, .DUPFD_CLOEXEC, c.int(fd)))
	if !testing.expect(t, reused >= 0, "duplicate the replacement endpoint") do return
	defer testing.expect_value(t, posix.close(reused), posix.result.OK)
	if !testing.expect_value(t, reused, fd) do return
	transport.upgrade_close(&stream)
	transport.upgrade_close(&stream)
	testing.expect_value(t, probe.calls, 1)
	expect_cleared(t, &stream)

	expect_byte(t, reused, replacement_peer, 'A')
	expect_byte(t, replacement_peer, reused, 'B')
}

@(test)
empty_owner_does_not_shutdown_or_close_socket :: proc(t: ^testing.T) {
	fd, peer, ok := loopback_pair(t)
	if !ok do return
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	defer testing.expect_value(t, posix.close(peer), posix.result.OK)

	// A numeric descriptor without conn.close conveys no socket authority.
	stream := transport.Upgrade{socket = net.TCP_Socket(fd)}
	transport.upgrade_close(&stream)
	expect_cleared(t, &stream)
	expect_byte(t, fd, peer, 'C')
	expect_byte(t, peer, fd, 'D')
}

@(test)
failed_resolution_leaves_no_upgrade_owner :: proc(t: ^testing.T) {
	SYNTHETIC_HOST :: "upgrade-owner.test"
	Probe :: struct { expected_host: bool, resolutions, dials: int }
	probe: Probe
	setup := transport.Test_Setup{
		ctx = &probe,
		resolve = proc(user: rawptr, host: string, _: []transport.Address) -> int {
			p := (^Probe)(user)
			p.expected_host = host == SYNTHETIC_HOST
			p.resolutions += 1
			return 0
		},
		dialed = proc(user: rawptr, _: transport.Address, _: u16) {
			(^Probe)(user).dials += 1
		},
	}
	hosts := [?]string{SYNTHETIC_HOST}
	client: transport.Client
	if !testing.expect_value(t, transport.client_open(&client, {hosts = hosts[:], test = &setup}), transport.Code.None) do return
	defer transport.client_close(&client)
	stream: transport.Upgrade
	admission := transport.Live_Admission{ctx = &probe, allowed = proc(_: rawptr) -> bool { return true }}
	failure := transport.upgrade_open(&stream, &client, "https://" + SYNTHETIC_HOST + "/_ws/control",
		"Bearer synthetic", admission, time.tick_now()._nsec + i64(transport.UPGRADE_STARTUP))
	testing.expect_value(t, failure, transport.Upgrade_Failure{code = .Resolution, delivery = .Not_Sent})
	testing.expect(t, probe.expected_host, "resolver was given the synthetic host")
	testing.expect_value(t, probe.resolutions, 1)
	testing.expect_value(t, probe.dials, 0)
	expect_cleared(t, &stream)
	transport.upgrade_close(&stream)
	expect_cleared(t, &stream)
}
