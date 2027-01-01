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

import approot "../../approot"
import catalog "../../catalog"
import intent "../../connectors/gmailwrite/intent"
import google "../../connectors/google"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import fp "../../flowplan"
import ph "../../planhost"
import rh "../../runhost"

@(private)
Gmail_Draft_Peers :: struct {
	roots: cert_store.Store,
	mail_port, token_port: u16,
	cut_at_mail_dial: bool,
	clock: Gmail_Draft_Clock,
}

@(private)
gmail_draft_fixture_approval :: proc(ctx: rawptr, view: fp.Gmail_View, binding: rh.Native_Gmail_Binding,
                                     preview: rh.Native_Connector_Preview, apply, confirm: string,
                                     fresh: bool) -> ([32]u8, bool) {
	peers := (^Gmail_Draft_Peers)(ctx)
	return gmail_draft_approval(view, binding, preview, apply, confirm, fresh, peers.clock)
}

@(private)
gmail_draft_fixture_parse_now :: proc(value: string) -> (i64, bool) {
	if len(value) == 0 || len(value) > 19 || value[0] < '1' || value[0] > '9' {return 0, false}
	for byte in transmute([]u8)value {
		if byte < '0' || byte > '9' {return 0, false}
	}
	return strconv.parse_i64(value, 10)
}

@(private)
gmail_draft_fixture_write_time :: proc(fd: posix.FD, marker: string, now: i64) -> bool {
	line: [64]u8
	rest := fmt.bprintf(line[:], "%s=%d\n", marker, now)
	for len(rest) > 0 {
		written := posix.write(fd, raw_data(rest), uint(len(rest)))
		if written < 0 && posix.errno() == .EINTR {continue}
		if written <= 0 {return false}
		rest = rest[int(written):]
	}
	return true
}

@(private)
gmail_draft_fixture_witness_consume :: proc(now: i64) -> bool {
	return gmail_draft_fixture_write_time(2, "GMAIL_DRAFT_WORKFLOW_CONSUME_NOW", now)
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
	return gmail_draft_dispatch(work, &token_client, &gmail_client, peers.clock)
}

// Python supplies private roots, real catalog files and loopback-only TLS
// peers. Use production admission, approval, dispatch and recovery with
// loopback transport and an optional invocation-local approval time.
@(test)
gmail_draft_loopback_workflow :: proc(t: ^testing.T) {
	peers: Gmail_Draft_Peers
	if supplied := posix.getenv("GMAIL_DRAFT_WORKFLOW_NOW"); supplied != nil {
		now, valid := gmail_draft_fixture_parse_now(string(supplied))
		if !testing.expect(t, valid, "invalid GMAIL_DRAFT_WORKFLOW_NOW") {return}
		peers.clock = {now, gmail_draft_fixture_witness_consume}
	}
	args_text := os.get_env("GMAIL_DRAFT_WORKFLOW_ARGS", context.allocator)
	defer delete(args_text)
	if args_text == "" {return}
	args, split := strings.split(args_text, "\n", context.allocator)
	if !testing.expect(t, split == nil && len(args) > 1) {return}
	defer delete(args)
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
	// lifetime: fixture main owns the catalog/run host call through worker join.
	adapter.gmail.ctx = &peers
	adapter.gmail.approval, adapter.gmail.draft = gmail_draft_fixture_approval, gmail_draft_fixture_effect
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
	if now, fixed := peers.clock.sample.?; fixed {
		if !testing.expect(t, gmail_draft_fixture_write_time(2, "GMAIL_DRAFT_WORKFLOW_NOW_APPLIED", now)) {return}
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

@(test)
gmail_draft_fixture_clock_uses_canonical_i64_and_exact_receipts :: proc(t: ^testing.T) {
	for value in ([?]string{"", "0", "01", "+1", "-1", " 1", "1 ", "1\n", "1s", "1_0", "１",
	                        "9223372036854775808", "10000000000000000000"}) {
		_, valid := gmail_draft_fixture_parse_now(value)
		testing.expectf(t, !valid, "accepted %q", value)
	}
	for row in ([?]struct{value: string, now: i64}{
		{"1", 1}, {"1000", 1000}, {"9223372036854775807", max(i64)},
	}) {
		now, valid := gmail_draft_fixture_parse_now(row.value)
		testing.expect(t, valid)
		testing.expect_value(t, now, row.now)
	}
	fds: [2]posix.FD
	if !testing.expect(t, posix.pipe(&fds) == .OK) {return}
	defer testing.expect(t, posix.close(fds[0]) == .OK)
	applied := gmail_draft_fixture_write_time(fds[1], "GMAIL_DRAFT_WORKFLOW_NOW_APPLIED", max(i64))
	consumed := gmail_draft_fixture_write_time(fds[1], "GMAIL_DRAFT_WORKFLOW_CONSUME_NOW", max(i64))
	closed := posix.close(fds[1]) == .OK
	if !testing.expect(t, applied && consumed && closed) {return}
	expected :: "GMAIL_DRAFT_WORKFLOW_NOW_APPLIED=9223372036854775807\n" +
	            "GMAIL_DRAFT_WORKFLOW_CONSUME_NOW=9223372036854775807\n"
	actual: [len(expected) + 1]u8
	count := 0
	for count < len(actual) {
		n := posix.read(fds[0], &actual[count], uint(len(actual) - count))
		if n < 0 && posix.errno() == .EINTR {continue}
		if !testing.expect(t, n >= 0) {return}
		if n == 0 {break}
		count += int(n)
	}
	testing.expect_value(t, string(actual[:count]), expected)
	testing.expect(t, !gmail_draft_fixture_write_time(-1, "GMAIL_DRAFT_WORKFLOW_CONSUME_NOW", 1))
}

@(test)
gmail_draft_fixture_expiry_preserves_the_reviewed_body :: proc(t: ^testing.T) {
	parent := os.get_env("TMPDIR", context.temp_allocator)
	if !testing.expect(t, parent != "", "provide a private TMPDIR") {return}
	made, mkdir_err := os.make_directory_temp(parent, "gmail-draft-clock-*", context.temp_allocator)
	if !testing.expect(t, mkdir_err == nil) {return}
	defer testing.expect(t, os.remove_all(made) == nil)
	native, clone_err := strings.clone_to_cstring(made, context.temp_allocator)
	if !testing.expect(t, clone_err == nil) {return}
	resolved: [posix.PATH_MAX + 1]u8
	if !testing.expect(t, posix.realpath(native, raw_data(resolved[:])) != nil) {return}
	home := string(cstring(&resolved[0]))
	previous, had_home := os.lookup_env_alloc("HOME", context.allocator)
	defer delete(previous)
	if !testing.expect(t, os.set_env("HOME", home) == nil) {return}
	defer {
		if had_home {testing.expect(t, os.set_env("HOME", previous) == nil)}
		else {testing.expect(t, os.unset_env("HOME"))}
	}

	app, created := approot.open(home, .App, true)
	if !testing.expect(t, created == .Ready) {return}
	defer testing.expect(t, posix.close(posix.FD(app)) == .OK)
	dir := intent.open_at(posix.FD(app), true)
	if !testing.expect(t, dir >= 0) {return}
	defer testing.expect(t, posix.close(dir) == .OK)
	app_info: posix.stat_t
	if !testing.expect(t, posix.fstat(posix.FD(app), &app_info) == .OK) {return}
	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	if !testing.expect(t, intent.key_at(dir, true, &key)) {return}
	view := fp.Gmail_View{
		version = fp.GMAIL_NATIVE_VERSION, operation = .Gmail_Draft_Create, account = "writer",
		mail_sha256 = "abababababababababababababababababababababababababababababababab",
	}
	binding := rh.Native_Gmail_Binding{
		app_device = u64(app_info.st_dev), app_inode = u64(app_info.st_ino), login = {0 = 1},
		credential_inode = 2, google_inode = 3,
	}
	preview := rh.Native_Connector_Preview{
		snapshot = {authority = {0 = 1}, id = "draft-clock", sequence = 1},
		source = {0 = 1}, instance = {0 = 2}, step = "draft",
	}
	subject, valid := gmail_draft_subject(view, binding, preview)
	if !testing.expect(t, valid) {return}
	body :: string("{\"message\":{\"raw\":\"cmV2aWV3ZWQ\"}}")
	issued :: 1000
	plan, signed := intent.sign({0 = 1}, subject, intent.storage_at(dir), transmute([]u8)body, issued, &key)
	if !testing.expect(t, signed && intent.save(dir, &plan, &key, transmute([]u8)body)) {return}
	id_hex: [32]u8
	confirm_hex: [64]u8
	apply := intent.hex_encode(plan.id[:], id_hex[:])
	confirm := intent.hex_encode(plan.confirmation[:], confirm_hex[:])
	adapter := gmail_workflow_adapter()
	production_approval := adapter.approval
	peers: Gmail_Draft_Peers
	adapter.ctx, adapter.approval = &peers, gmail_draft_fixture_approval
	for offset in ([?]i64{-1, 300, 0, 299}) {
		peers.clock = {sample = issued + offset}
		fresh_tag, fresh := adapter.approval(adapter.ctx, view, binding, preview, apply, confirm, true)
		in_window := offset == 0 || offset == 299
		testing.expect_value(t, fresh, in_window)
		testing.expect_value(t, fresh_tag, ([32]u8)(plan.confirmation) if in_window else {})
		tag, recovered := adapter.approval(adapter.ctx, view, binding, preview, apply, confirm, false)
		testing.expect(t, recovered && tag == ([32]u8)(plan.confirmation))
		reopened: intent.Plan
		frozen: [len(body)]u8
		testing.expect(t, intent.load(dir, plan.id, &key, &reopened) && reopened == plan)
		testing.expect(t, intent.unused(dir, &plan) && intent.load_body(dir, &plan, frozen[:]) && string(frozen[:]) == body)
	}
	body_path_buf: [approot.MAX_PATH]u8
	app_path, located := approot.locate(home, .App, body_path_buf[:])
	if !testing.expect(t, located) {return}
	body_path := fmt.tprintf("%s/%s/%s.body-v1", app_path, intent.DIRECTORY, apply)
	if !testing.expect(t, os.exists(body_path)) {return}
	// The ordinary adapter still cleans up an unused plan at genuine wall expiry.
	_, fresh := production_approval(nil, view, binding, preview, apply, confirm, true)
	testing.expect(t, !fresh && !os.exists(body_path) && intent.unused(dir, &plan))
}
