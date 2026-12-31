package main

import "core:crypto/cert_store"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"

import catalog "../../catalog"
import google "../../connectors/google"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import ph "../../planhost"
import rh "../../runhost"

@(private)
Gmail_Draft_Peers :: struct {
	roots: cert_store.Store,
	mail_port, token_port: u16,
	cut_at_mail_dial: bool,
}

@(private)
gmail_draft_fixture_effect :: proc(ctx: rawptr, work: ^rh.Native_Gmail_Work) -> (rh.Native_Gmail_Draft, rh.Native_Result) {
	peers := (^Gmail_Draft_Peers)(ctx)
	mail, has_mail := registry.find("gmail-write")
	tokens, has_tokens := registry.find(google.SERVICE)
	if !has_mail || !has_tokens {return {}, .Failed}
	grants := [?]transport.Test_Grant{
		{host = "gmail.googleapis.com", address = {127, 0, 0, 1}, port = peers.mail_port},
		{host = "oauth2.googleapis.com", address = {127, 0, 0, 1}, port = peers.token_port},
	}
	// lifetime: the clients borrow the setup and the worker's peers until
	// synchronous dispatch returns and the clients close.
	setup := transport.Test_Setup{
		grants = grants[:], roots = &peers.roots, ctx = peers,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0},
		dialed = proc(ctx: rawptr, _: transport.Address, port: u16) {
			p := (^Gmail_Draft_Peers)(ctx)
			if p.cut_at_mail_dial && port == p.mail_port {posix._exit(42)}
		},
	}
	token_client, gmail_client: transport.Client
	defer transport.client_close(&token_client)
	defer transport.client_close(&gmail_client)
	if transport.client_open(&token_client, {hosts = tokens.hosts, test = &setup}) != .None ||
	   transport.client_open(&gmail_client, {hosts = mail.hosts, test = &setup}) != .None {return {}, .Failed}
	return gmail_draft_dispatch(work, &token_client, &gmail_client)
}

// Python supplies private roots, real catalog files and loopback-only TLS
// peers. Use the production admission, approval, dispatch and recovery. The
// only substituted effect dependency is the two connected transport clients.
@(test)
gmail_draft_loopback_workflow :: proc(t: ^testing.T) {
	args_text := os.get_env("GMAIL_DRAFT_WORKFLOW_ARGS", context.allocator)
	defer delete(args_text)
	if args_text == "" {return}
	args, split := strings.split(args_text, "\n", context.allocator)
	if !testing.expect(t, split == nil && len(args) > 1) {return}
	defer delete(args)
	peers: Gmail_Draft_Peers
	cert_store.init(&peers.roots)
	defer cert_store.destroy(&peers.roots)
	for name, i in ([2]string{"GMAIL_DRAFT_MAIL_PORT", "GMAIL_DRAFT_TOKEN_PORT"}) {
		value := os.get_env(name, context.allocator)
		defer delete(value)
		port, parsed := strconv.parse_u64(value)
		if !testing.expect(t, parsed && port > 0 && port <= 65535) {return}
		if i == 0 {peers.mail_port = u16(port)} else {peers.token_port = u16(port)}
	}
	for name in ([2]string{"GMAIL_DRAFT_MAIL_CA", "GMAIL_DRAFT_TOKEN_CA"}) {
		path := os.get_env(name, context.allocator)
		defer delete(path)
		pem, read := os.read_entire_file(path, context.allocator)
		if !testing.expect(t, read == nil) {return}
		defer delete(pem)
		if !testing.expect(t, cert_store.append_pem(&peers.roots, pem) == nil) {return}
	}
	cut := os.get_env("GMAIL_DRAFT_CUT_AT_DIAL", context.allocator)
	defer delete(cut)
	peers.cut_at_mail_dial = cut == "1"
	cfg: Public_Workflow_Config
	adapter := public_workflow_adapter(&cfg)
	defer public_workflow_config_release(&cfg)
	if !testing.expect(t, adapter.gmail.approval == gmail_workflow_draft_approval && adapter.gmail.draft == gmail_workflow_draft) {return}
	adapter.gmail.ctx, adapter.gmail.draft = &peers, gmail_draft_fixture_effect
	// Crossed approvals must be rejected at admission. Keep the unrelated
	// provider boundary offline even if that check regresses.
	cfg.connector.run = proc(_: rawptr, _: ^rh.Native_Dispatch, _: []u8, _: mem.Allocator) -> (int, rh.Native_Result) {
		posix._exit(46)
	}
	drop := os.get_env("GMAIL_DRAFT_DROP_OUTPUT", context.allocator)
	defer delete(drop)
	saved_stdout := posix.FD(-1)
	defer if saved_stdout >= 0 {_ = posix.close(saved_stdout)}
	if drop == "1" {
		pipes: [2]posix.FD
		if !testing.expect(t, posix.pipe(&pipes) == .OK) {return}
		defer _ = posix.close(pipes[1])
		if !testing.expect(t, posix.close(pipes[0]) == .OK) {return}
		saved_stdout = posix.dup(posix.FD(1))
		if !testing.expect(t, saved_stdout >= 0) {return}
		if !testing.expect(t, posix.dup2(pipes[1], posix.FD(1)) >= 0) {return}
	}
	code := gmail_draft_fixture_main(args, adapter)
	if saved_stdout >= 0 && !testing.expect(t, posix.dup2(saved_stdout, posix.FD(1)) >= 0) {return}
	_ = fmt.eprintf("GMAIL_DRAFT_WORKFLOW_EXIT=%d\n", code)
}

@(private)
gmail_draft_fixture_main :: proc(args: []string, adapter: rh.Native_Adapter) -> int {
	verb, tail := args[0], args[1:]
	if verb != "run" {return rh.process_main(verb, tail, public_native = adapter)}
	req, parsed := rh.parse_request("run", tail)
	if parsed != .Ok || !req.has_snapshot {return 2}
	root, verified := catalog_read_root()
	if !verified {return 1}
	if !catalog_run_roots_apart(root, req.root) {
		catalog_close_root(root)
		return 1
	}
	state := Catalog_Run_State{
		root = root,
		expected = catalog.Snapshot{authority = req.snapshot.authority, id = req.snapshot.id, sequence = req.snapshot.sequence},
		inputs = ph.input_view(&req.inputs),
	}
	host := rh.Catalog_Host{ctx = &state, begin = catalog_run_begin, revalidate = catalog_run_revalidate, release = catalog_run_release}
	code := rh.catalog_main(req, &host, adapter)
	if state.opened {_ = catalog_run_release(&state)}
	if state.retained {_ = catalog_run_close_owner(&state)}
	if !state.retained && !catalog_close_root_checked(root) {return 1}
	return code
}
