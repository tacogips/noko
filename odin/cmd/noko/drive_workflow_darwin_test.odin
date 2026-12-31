#+build darwin
#+test
package main

import "core:crypto/cert_store"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fp "../../flowplan"
import rh "../../runhost"
import gd "../../connectors/googledocs"
import transport "../../connectors/transport"

@(private)
Drive_Peers :: struct {
	roots: cert_store.Store,
	grants: [3]transport.Test_Grant,
	setup: transport.Test_Setup,
	cut: bool,
}

@(private)
drive_fixture_open :: proc(ctx: rawptr, oauth, api: ^transport.Client) -> bool {
	peers := (^Drive_Peers)(ctx)
	return transport.client_open(oauth, {hosts = drive_token_hosts[:], test = &peers.setup}) == .None &&
	       transport.client_open(api, {hosts = drive_api_hosts[:], test = &peers.setup}) == .None
}

@(test)
drive_loopback_workflow :: proc(t: ^testing.T) {
	args_text := os.get_env("DRIVE_WORKFLOW_ARGS", context.allocator)
	defer delete(args_text)
	if args_text == "" {return}
	args, split := strings.split(args_text, "\n", context.allocator)
	if !testing.expect(t, split == nil && len(args) > 1) {return}
	defer delete(args)

	peers: Drive_Peers
	cert_store.init(&peers.roots)
	defer cert_store.destroy(&peers.roots)
	for host, i in ([3]string{DRIVE_OAUTH_HOST, DRIVE_API_HOST, gd.UPLOAD_HOST}) {
		port_key := fmt.tprintf("DRIVE_PEER_%d_PORT", i)
		port_text := os.get_env(port_key, context.allocator)
		defer delete(port_text)
		port, parsed := strconv.parse_u64(port_text)
		if !testing.expect(t, parsed && port > 0 && port <= 65535) {return}
		peers.grants[i] = {host = host, address = {127, 0, 0, 1}, port = u16(port)}
		ca_key := fmt.tprintf("DRIVE_PEER_%d_CA", i)
		path := os.get_env(ca_key, context.allocator)
		defer delete(path)
		pem, read := os.read_entire_file(path, context.allocator)
		if !testing.expect(t, read == nil) {return}
		defer delete(pem)
		if !testing.expect(t, cert_store.append_pem(&peers.roots, pem) == nil) {return}
	}
	cut := os.get_env("DRIVE_CUT_AT_DIAL", context.allocator)
	defer delete(cut)
	peers.cut = cut == "1"
	peers.setup = {
		ctx = &peers, grants = peers.grants[:], roots = &peers.roots,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0},
		dialed = proc(ctx: rawptr, _: transport.Address, port: u16) {
			p := (^Drive_Peers)(ctx)
			if p.cut && port == p.grants[1].port {posix._exit(42)}
		},
	}

	cfg: Public_Workflow_Config
	adapter := public_workflow_adapter(&cfg)
	defer public_workflow_config_release(&cfg)
	if !testing.expect(t, adapter.services.bind == service_workflow_bind &&
	                      adapter.services.run == service_workflow_run) {return}
	// lifetime: fixture peers remain pinned through the synchronous catalog host
	// call and physical worker join. Only the transport clients are substituted.
	adapter.services.ctx = &peers
	adapter.services.run = proc(ctx: rawptr, d: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, rh.Native_Result) {
		return drive_workflow_run_clients(d, out, a, ctx, drive_fixture_open)
	}
	adapter.gmail = {}
	adapter.run = proc(_: rawptr, _: ^rh.Native_Dispatch, _: []u8, _: mem.Allocator) -> (int, rh.Native_Result) {
		return 0, .Refused
	}
	cfg.connector = {}
	code := gmail_draft_fixture_main(args, adapter)
	_ = fmt.eprintf("DRIVE_WORKFLOW_EXIT=%d\n", code)
}

@(test)
drive_wrong_arms_and_unsigned_dispatch_do_not_open_clients :: proc(t: ^testing.T) {
	opened := false
	work := rh.Native_Dispatch{op = .Drive, view = fp.Drive_View{}}
	out: [64]u8
	n, result := drive_workflow_run_clients(&work, out[:], context.allocator, &opened,
		proc(ctx: rawptr, _, _: ^transport.Client) -> bool {
			(^bool)(ctx)^ = true
			return false
		})
	testing.expect(t, !opened && n == 0 && result == .Refused && out == {})
}
