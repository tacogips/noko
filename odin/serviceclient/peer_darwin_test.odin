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
}
