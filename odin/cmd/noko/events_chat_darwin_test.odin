#+test
#+build darwin
package main

import "core:crypto/cert_store"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:sync"
import "core:testing"
import chat "../../connectors/eventchat"
import transport "../../connectors/transport"
import evs "../../eventsserve"

@(private = "file")
chat_peer_setup: transport.Test_Setup
@(private = "file")
chat_peer_dials: u32

@(private = "file")
chat_peer_open :: proc(c: ^chat.Client, desc: evs.Remote_Descriptor, binding: evs.Digest,
                       token: string, a: mem.Allocator) -> bool {
	return chat.open(c, desc, binding, token, a, &chat_peer_setup)
}

// Run by tests/events_emit_serve/chat_inputs.py in a fresh process per case.
// The process enters the same events_main as the installed command.
@(test)
events_chat_primary_serve_loopback :: proc(t: ^testing.T) {
	mode := ees_env("CHAT_INPUT_MODE")
	if !testing.expect(t, mode == "serve" || mode == "deny") do return
	args := []string{"serve", "--source-grants", "--remote-sources", "--runtime-environment-channel", "stdin", "--limit", "4"}
	dials, ok := chat_peer_serve(t, args)
	if !ok do return
	if mode == "serve" {
		testing.expect(t, dials >= 4)
	} else {
		testing.expect_value(t, dials, 0)
	}
}

// Each invocation has a fresh process, private root, synthetic frame and
// loopback-only trust. Replies and reads go through the real serve composition.
@(test)
events_origin_chat_serve :: proc(t: ^testing.T) {
	args := [?]string{"serve", "--source-grants", "--remote-sources",
	                 "--runtime-environment-channel", "stdin", "", "", ""}
	count := 5
	if ees_env("CHAT_ORIGIN_REPLIES") == "1" {
		args[count] = "--chat-replies"
		count += 1
	}
	if limit := ees_env("CHAT_ORIGIN_LIMIT"); limit != "" {
		args[count], args[count+1] = "--limit", limit
		count += 2
	}
	dials, ok := chat_peer_serve(t, args[:count])
	if ok && ees_env("CHAT_ORIGIN_ZERO_DIALS") == "1" do testing.expect_value(t, dials, 0)
}

@(test)
events_origin_relay_stream :: proc(t: ^testing.T) {
	args := []string{"serve", "--source-grants", "--remote-sources",
	                 "--runtime-environment-channel", "stdin", "--limit", "2"}
	dials, ok := chat_peer_serve(t, args, relay_stream = true)
	if ok do testing.expect_value(t, dials, 2)
}

@(private = "file")
origin_relay_open :: proc(user: rawptr, host: ^Ees_Sources, reader: ^Ees_Reader, _: mem.Allocator) -> (rawptr, bool) {
	return ees_relay_open({
		descriptor = reader.remote.descriptor,
		binding = reader.store.binding,
		base_fd = host.remote.base_fd,
		store = &reader.store,
		existing_position = len(reader.store.data) != 0,
		test = (^transport.Test_Setup)(user),
	}, host.allocator)
}

@(private = "file")
chat_peer_serve :: proc(t: ^testing.T, args: []string, relay_stream := false) -> (u32, bool) {
	expected, valid := strconv.parse_int(ees_env("CHAT_INPUT_EXIT"))
	port, port_ok := strconv.parse_u64(ees_env("CHAT_INPUT_PORT"))
	if !testing.expect(t, valid && port_ok && port > 0 && port <= 65535, "use the private TLS harness") do return 0, false
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	pem, err := os.read_entire_file(ees_env("CHAT_INPUT_CA"), context.allocator)
	if !testing.expect(t, err == nil) do return 0, false
	defer delete(pem)
	if !testing.expect(t, cert_store.append_pem(&roots, pem) == nil) do return 0, false
	grants := [1]transport.Test_Grant{{host = "api.fixture.test", address = {127, 0, 0, 1}, port = u16(port)}}
	// lifetime: events_main joins all workers and closes all clients before
	// returning. Only the test process owns the grants and trust store.
	chat_peer_setup = {
		grants = grants[:], roots = &roots,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0},
		dialed = proc(_: rawptr, _: transport.Address, _: u16) {sync.atomic_add(&chat_peer_dials, 1)},
	}
	sync.atomic_store(&chat_peer_dials, 0)
	ees_chat_test_open = chat_peer_open
	defer {
		ees_chat_test_open = nil
		chat_peer_setup = {}
	}
	exit: int
	if relay_stream {
		drivers := ees_remote_drivers()
		ees_relay_install(&drivers)
		drivers[.Relay_Stream].open = origin_relay_open
		// lifetime: ees_command drains the reader before the trust store is destroyed.
		drivers[.Relay_Stream].user = &chat_peer_setup
		exit = ees_command(args, drivers)
	} else {
		exit = events_main(args)
	}
	ok := testing.expect_value(t, exit, expected)
	return sync.atomic_load(&chat_peer_dials), ok
}
