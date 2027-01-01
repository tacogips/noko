#+test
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
import transport "../../connectors/transport"
import rh "../../runhost"

@(private)
Calendar_Test_Peers :: struct {
	setup: transport.Test_Setup,
	cut_after_receipt: bool,
}

// The shared dispatcher still selects, checks, issues and settles the worker.
// Only the synchronous clients use the in-process loopback test grants.
@(private)
calendar_loopback_dispatch :: proc(ctx: rawptr, d: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, rh.Native_Result) {
	if d.op != .Calendar {posix._exit(46)}
	home, found := os.lookup_env_alloc("HOME", context.allocator)
	if !found {return 0, .Refused}
	defer delete(home)
	peers := (^Calendar_Test_Peers)(ctx)
	n, result := calendar_dispatch_at(home, d, out, a, &peers.setup)
	if result == .Ok && peers.cut_after_receipt {posix._exit(42)}
	return n, result
}

// tests/productivitynative/calendar/journey.py supplies private stores and peers.
@(test)
calendar_loopback_workflow :: proc(t: ^testing.T) {
	raw := os.get_env("CALENDAR_WORKFLOW_ARGS", context.allocator)
	defer delete(raw)
	if raw == "" {return}
	args, split := strings.split(raw, "\n", context.allocator)
	if !testing.expect(t, split == nil && len(args) > 1) {return}
	defer delete(args)
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	grants := [2]transport.Test_Grant{
		{host = "www.googleapis.com", address = {127, 0, 0, 1}},
		{host = "oauth2.googleapis.com", address = {127, 0, 0, 1}},
	}
	for key, i in ([2]string{"CALENDAR_WORKFLOW_API_PORT", "CALENDAR_WORKFLOW_TOKEN_PORT"}) {
		value := os.get_env(key, context.allocator)
		defer delete(value)
		port, valid := strconv.parse_u64(value)
		if !testing.expect(t, valid && port != 0 && port <= u64(max(u16))) {return}
		grants[i].port = u16(port)
	}
	for key in ([2]string{"CALENDAR_WORKFLOW_API_CA", "CALENDAR_WORKFLOW_TOKEN_CA"}) {
		value := os.get_env(key, context.allocator)
		defer delete(value)
		pem, read := os.read_entire_file(value, context.allocator)
		if !testing.expect(t, read == nil) {return}
		defer delete(pem)
		if !testing.expect(t, cert_store.append_pem(&roots, pem) == nil) {return}
	}
	cut := os.get_env("CALENDAR_WORKFLOW_CUT_AFTER_RECEIPT", context.allocator)
	defer delete(cut)
	peers := Calendar_Test_Peers{cut_after_receipt = cut == "1"}
	peers.setup = {
		roots = &roots, grants = grants[:], ctx = &peers,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0},
		dialed = proc(_: rawptr, a: transport.Address, _: u16) {
			if a != transport.ipv4(127, 0, 0, 1) {posix._exit(46)}
		},
	}
	cfg: Public_Workflow_Config
	adapter := public_workflow_adapter(&cfg)
	defer public_workflow_config_release(&cfg)
	if !testing.expect(t, adapter.services.bind == service_workflow_bind && adapter.services.run == service_workflow_run) {return}
	adapter.services.ctx, adapter.services.run = &peers, calendar_loopback_dispatch
	adapter.gmail = {}
	// Do not let a different adapter contact a provider if admission regresses.
	adapter.run = proc(_: rawptr, _: ^rh.Native_Dispatch, _: []u8, _: mem.Allocator) -> (int, rh.Native_Result) {
		posix._exit(46)
	}
	code := gmail_draft_fixture_main(args, adapter)
	_ = fmt.eprintf("CALENDAR_WORKFLOW_EXIT=%d\n", code)
}

@(test)
calendar_saved_cli_exact_flags :: proc(t: ^testing.T) {
	good := [10]string{"calendar", "update", "--account", "cw", "--grant", "update", "--plan",
		"--snapshot", "TOKEN", "--step"}
	tail := [11]string{}
	copy(tail[:], good[:])
	tail[10] = "use"
	_, valid := calendar_cli_options(tail[:])
	testing.expect(t, valid)
	bad := tail
	bad[5] = "raw_write"
	_, valid = calendar_cli_options(bad[:])
	testing.expect(t, !valid)
	bad = tail
	bad[9] = "--grant"
	_, valid = calendar_cli_options(bad[:])
	testing.expect(t, !valid)
	bad = tail
	bad[9] = "--id"
	_, valid = calendar_cli_options(bad[:])
	testing.expect(t, !valid)
}
