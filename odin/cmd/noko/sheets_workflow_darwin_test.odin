#+build darwin
package main

import "core:crypto/cert_store"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import spec "../../connectors/googledocs/spec"
import transport "../../connectors/transport"
import rh "../../runhost"

@(private)
Sheets_Test_Peer :: struct {
	setup: transport.Test_Setup,
	port: u16,
	crash_at_dial: bool,
}

@(private)
sheets_test_dispatch :: proc(ctx: rawptr, dispatch: ^rh.Native_Dispatch, out: []u8, allocator: mem.Allocator) -> (int, rh.Native_Result) {
	if dispatch == nil || dispatch.op != .Sheets {return 0, .Refused}
	peer := (^Sheets_Test_Peer)(ctx)
	return sheets_workflow_dispatch(dispatch, out, allocator, &peer.setup)
}

// The Python journey supplies only private descriptors and TLS material. The
// actual catalog host, grant selection, bind callback and journal still run.
@(test)
sheets_saved_loopback_workflow :: proc(t: ^testing.T) {
	command := os.get_env("SHEETS_TEST_WORKFLOW", context.allocator)
	defer delete(command)
	if command == "" {return}
	args, split := strings.split(command, "\n", context.allocator)
	if !testing.expect(t, split == nil && len(args) >= 2) {return}
	defer delete(args)
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	grants := [2]transport.Test_Grant{
		{host = spec.SHEETS_HOST, address = {127, 0, 0, 1}},
		{host = "oauth2.googleapis.com", address = {127, 0, 0, 1}},
	}
	for name, i in ([2]string{"SHEETS_TEST_API_PORT", "SHEETS_TEST_TOKEN_PORT"}) {
		port_text := os.get_env(name, context.allocator)
		defer delete(port_text)
		port, valid := strconv.parse_u64(port_text)
		if !testing.expect(t, valid && port > 0 && port <= 65535) {return}
		grants[i].port = u16(port)
	}
	for name in ([2]string{"SHEETS_TEST_API_CA", "SHEETS_TEST_TOKEN_CA"}) {
		path := os.get_env(name, context.allocator)
		defer delete(path)
		pem, read := os.read_entire_file(path, context.allocator)
		if !testing.expect(t, read == nil) {return}
		defer delete(pem)
		if !testing.expect(t, cert_store.append_pem(&roots, pem) == nil) {return}
	}
	cut := os.get_env("SHEETS_TEST_CUT_AT_DIAL", context.allocator)
	defer delete(cut)
	peer := Sheets_Test_Peer{port = grants[0].port, crash_at_dial = cut == "1"}
	// lifetime: grants, cert store, peer, adapter and its config stay alive
	// until the runhost has joined all physical workers.
	peer.setup = {
		grants = grants[:], roots = &roots, ctx = &peer,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0},
		dialed = proc(ctx: rawptr, _: transport.Address, port: u16) {
			p := (^Sheets_Test_Peer)(ctx)
			if p.crash_at_dial && port == p.port {posix._exit(42)}
		},
	}
	config: Public_Workflow_Config
	adapter := public_workflow_adapter(&config)
	defer public_workflow_config_release(&config)
	if !testing.expect(t, adapter.services.bind == service_workflow_bind &&
	                      adapter.services.run == service_workflow_run) {return}
	adapter.services.ctx, adapter.services.run = &peer, sheets_test_dispatch
	code := gmail_draft_fixture_main(args, adapter)
	_ = fmt.eprintf("SHEETS_WORKFLOW_EXIT=%d\n", code)
}
