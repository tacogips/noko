#+test
package serviceclient

import "core:sys/posix"
import "core:testing"
import "core:time"

@(test)
accepted_descriptor_matches_only_its_process :: proc(t: ^testing.T) {
	server := posix.socket(.INET, .STREAM, posix.Protocol(0))
	if !testing.expect(t, server >= 0) {return}
	defer posix.close(server)
	address := loopback(0)
	if !testing.expect(t, posix.bind(server, (^posix.sockaddr)(&address), size_of(address)) == .OK) {return}
	if !testing.expect(t, posix.listen(server, 1) == .OK) {return}
	listening, valid := socket_address(server, false)
	if !testing.expect(t, valid) {return}
	client := posix.socket(.INET, .STREAM, posix.Protocol(0))
	if !testing.expect(t, client >= 0) {return}
	defer posix.close(client)
	if !testing.expect(t, posix.connect(client, (^posix.sockaddr)(&listening), size_of(listening)) == .OK) {return}
	own, ok := process_pin(i32(posix.getpid()))
	if !testing.expect(t, ok) {return}
	local, local_ok := socket_address(client, false)
	if !testing.expect(t, local_ok) {return}
	match, inspectable := accepted_socket(own, local, listening)
	testing.expect(t, inspectable && !match, "a listener is not an accepted peer")
	accepted := posix.accept(server, nil, nil)
	if !testing.expect(t, accepted >= 0) {return}
	deadline := time.tick_add(time.tick_now(), time.Second)
	testing.expect(t, owns_peer(client, u16(listening.port), own, deadline))
	wrong, wrong_ok := process_pin(i32(posix.getppid()))
	if !testing.expect(t, wrong_ok) {return}
	match, _ = accepted_socket(wrong, local, listening)
	testing.expect(t, !match, "the parent does not own the accepted descriptor")
	testing.expect(t, posix.close(accepted) == .OK)
	match, _ = accepted_socket(own, local, listening)
	testing.expect(t, !match, "a closed peer is no longer attributable")
	first_write_cases(t)
}

@(private = "file")
first_write_cases :: proc(t: ^testing.T) {
	pin, ok := process_pin(i32(posix.getpid()))
	if !testing.expect(t, ok) {return}
	payload, err := make([]u8, 4 * 1024 * 1024)
	if !testing.expect_value(t, err, nil) {return}
	defer delete(payload)
	for &b in payload {b = 'x'}
	hello := [5]u8{'h', 'e', 'l', 'l', 'o'}
	stop :: proc() -> bool {return true}

	Case :: enum {Live, Stopped, Expired, Changed_Pin, Partial}
	visited := 0
	for c in Case {
		fds: [2]posix.FD
		if !testing.expect_value(t, posix.socketpair(.UNIX, .STREAM, posix.Protocol(0), &fds), .OK) {return}
		defer testing.expect_value(t, posix.close(fds[0]), .OK)
		defer testing.expect_value(t, posix.close(fds[1]), .OK)
		if !testing.expect(t, nonblocking(fds[0]) >= 0 && nonblocking(fds[1]) >= 0) {return}
		budget := Submit_Budget{deadline = time.tick_add(time.tick_now(), time.Second)}
		launch := Launch_Grant{pin = pin}
		data := hello[:]
		switch c {
		case .Live:
		case .Stopped: budget.stop = stop
		case .Expired: budget.deadline = time.tick_add(time.tick_now(), -time.Second)
		case .Changed_Pin: launch.pin.start_usec += 1
		case .Partial: data = payload
		}
		n, issue := submit_first_write(fds[0], data, launch, nil, budget)
		switch c {
		case .Live: testing.expect_value(t, n, 5)
		case .Stopped, .Changed_Pin: testing.expectf(t, n <= 0, "%v wrote %v bytes", c, n)
		case .Expired: testing.expect_value(t, n, 0)
		case .Partial: testing.expectf(t, n > 0 && n < len(data), "wanted partial write, got %v bytes", n)
		}
		want := Error.None if c == .Live || c == .Partial else Error.Unavailable
		testing.expectf(t, issue == want, "%v: wanted %v, got %v", c, want, issue)

		received := 0
		buf: [4096]u8
		for {
			size := posix.read(fds[1], &buf[0], len(buf))
			if size < 0 && posix.errno() == .EINTR {continue}
			if size < 0 && posix.errno() == .EAGAIN {break}
			if !testing.expectf(t, size > 0 && received + int(size) <= len(data),
				"%v: unexpected read %v after %v bytes", c, size, received) {return}
			for b, i in buf[:int(size)] {
				if b != data[received + i] {
					testing.expectf(t, false, "%v: wrong byte at %v", c, received + i)
					return
				}
			}
			received += int(size)
		}
		expected := 0
		if c == .Live {expected = 5}
		if c == .Partial {expected = n}
		testing.expectf(t, received == expected, "%v: wanted %v bytes at peer, got %v", c, expected, received)
		visited += 1
	}
	testing.expect_value(t, visited, 5)
	budget := Submit_Budget{deadline = time.tick_add(time.tick_now(), time.Second), stop = stop}
	testing.expect_value(t, submit_publish(hello[:], nil, budget, false), Error.Unavailable)
	testing.expect_value(t, submit_publish(hello[:], nil, budget, true), Error.Unavailable)
}

