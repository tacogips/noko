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
	expected, valid := strconv.parse_int(ees_env("CHAT_INPUT_EXIT"))
	port, port_ok := strconv.parse_u64(ees_env("CHAT_INPUT_PORT"))
	if !testing.expect(t, valid && port_ok && port > 0 && port <= 65535, "use the private chat_inputs.py harness") do return
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	pem, err := os.read_entire_file(ees_env("CHAT_INPUT_CA"), context.allocator)
	if !testing.expect(t, err == nil) do return
	defer delete(pem)
	if !testing.expect(t, cert_store.append_pem(&roots, pem) == nil) do return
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
	args := []string{"serve", "--source-grants", "--remote-sources", "--runtime-environment-channel", "stdin", "--limit", "4"}
	mode := ees_env("CHAT_INPUT_MODE")
	if !testing.expect(t, mode == "serve" || mode == "deny") do return
	if !testing.expect_value(t, events_main(args), expected) do return
	dials := sync.atomic_load(&chat_peer_dials)
	if mode == "serve" {
		testing.expect(t, dials >= 4)
	} else {
		testing.expect_value(t, dials, 0)
	}
}
