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
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import cal "../../connectors/calendar"
import spec "../../connectors/calendar/spec"
import google "../../connectors/google"
import registry "../../connectors/registry"
import secret "../../connectors/secret"
import transport "../../connectors/transport"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
Calendar_Test_Peers :: struct {
	pair: transport.Loopback_Pair,
	cut_after_receipt: bool,
}

@(private)
calendar_loopback_open :: proc(ctx: rawptr, client: ^transport.Client, hosts: []string, allocator: mem.Allocator) -> transport.Code {
	if ctx == nil || len(hosts) != 1 ||
	   hosts[0] != "www.googleapis.com" && hosts[0] != "oauth2.googleapis.com" {return .Invalid_Request}
	peers := (^Calendar_Test_Peers)(ctx)
	return transport.loopback_pair_open(&peers.pair, client, hosts, allocator)
}

// The shared dispatcher still selects, checks, issues and settles the worker.
// Only the synchronous clients use the in-process loopback test grants.
@(private)
calendar_loopback_dispatch :: proc(ctx: rawptr, d: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, rh.Native_Result) {
	if d == nil || d.op != .Calendar {posix._exit(46)}
	home, found := os.lookup_env_alloc("HOME", context.allocator)
	if !found {return 0, .Refused}
	defer delete(home)
	peers := (^Calendar_Test_Peers)(ctx)
	n, result := calendar_dispatch_at(home, d, out, a, calendar_loopback_open, ctx)
	if result == .Ok && peers != nil && peers.cut_after_receipt {posix._exit(42)}
	return n, result
}

// tests/productivitynative/calendar/journey.py supplies private stores and peers.
@(test)
calendar_loopback_workflow :: proc(t: ^testing.T) {
	raw := os.get_env("CALENDAR_WORKFLOW_ARGS", context.allocator)
	defer delete(raw)
	if raw == "" {return}
	args, split := strings.split(raw, "\n", context.allocator)
	if !testing.expect(t, split == nil) {return}
	defer delete(args)
	if !testing.expect(t, len(args) > 1) {return}
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	ports: [2]u16
	for key, i in ([2]string{"CALENDAR_WORKFLOW_API_PORT", "CALENDAR_WORKFLOW_TOKEN_PORT"}) {
		value := os.get_env(key, context.allocator)
		defer delete(value)
		port, valid := strconv.parse_u64(value)
		if !testing.expect(t, valid && port != 0 && port <= u64(max(u16))) {return}
		ports[i] = u16(port)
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
	if !testing.expect(t, transport.loopback_pair_init(&peers.pair,
		{"www.googleapis.com", "oauth2.googleapis.com"}, ports, &roots, &peers,
		proc(_: rawptr, a: transport.Address, _: u16) {
			if a != transport.ipv4(127, 0, 0, 1) {posix._exit(46)}
		},
		nil)) {return}
	cfg: Public_Workflow_Config
	adapter := public_workflow_adapter(&cfg)
	defer public_workflow_config_release(&cfg)
	if !testing.expect(t, adapter.services.bind == service_workflow_bind && adapter.services.run == service_workflow_run) {return}
	// lifetime: args, config, peers and roots survive cancellation, the last
	// callback, guard and physical worker joins, and both client closes.
	// The deliberate _exit cuts terminate the process before deferred cleanup.
	adapter.services.ctx, adapter.services.run = &peers, calendar_loopback_dispatch
	adapter.gmail = {}
	// Do not let a different adapter contact a provider if admission regresses.
	adapter.run = proc(_: rawptr, _: ^rh.Native_Dispatch, _: []u8, _: mem.Allocator) -> (int, rh.Native_Result) {
		posix._exit(46)
	}
	code := gmail_draft_fixture_main(args, adapter)
	_ = fmt.eprintf("CALENDAR_WORKFLOW_EXIT=%d\n", code)
}

// This probe belongs to one synchronous dispatch. The address token is only
// compared while both clients exist, and never converted back to a pointer.
@(private)
Calendar_Open_Probe :: struct {
	t: ^testing.T,
	peers: ^Calendar_Test_Peers,
	hosts: [2][]string,
	allocator: mem.Allocator,
	first_address: uintptr,
	calls, fail_on, live_checks: int,
	stopped, deny_live: bool,
}

@(private)
calendar_record_open :: proc(ctx: rawptr, client: ^transport.Client, hosts: []string, allocator: mem.Allocator) -> transport.Code {
	probe := (^Calendar_Open_Probe)(ctx)
	i := probe.calls
	probe.calls += 1
	if !testing.expect(probe.t, i < len(probe.hosts) && client != nil) {return .Invalid_Request}
	expected := probe.hosts[i]
	if !testing.expect(probe.t, len(hosts) == 1 && len(hosts) == len(expected) &&
	                   raw_data(hosts) == raw_data(expected) && hosts[0] == expected[0], "registry hosts in OAuth/API order") ||
	   !testing.expect(probe.t, allocator.procedure == probe.allocator.procedure && allocator.data == probe.allocator.data) ||
	   !testing.expect(probe.t, !client.ready && client.allocator.procedure == nil, "stationary client starts empty") {return .Invalid_Request}
	address := uintptr(rawptr(client))
	if i == 0 {
		probe.first_address = address
	} else if !testing.expect(probe.t, address != probe.first_address, "clients must be distinct") {
		return .Invalid_Request
	}
	code := calendar_loopback_open(probe.peers, client, hosts, allocator)
	if !testing.expect_value(probe.t, code, transport.Code.None) {return code}
	if probe.calls == probe.fail_on {return .Memory}
	// Both opens may succeed under network denial. Stop at the execution guard
	// before acquisition. The loopback journey exercises successful execution.
	if i == 1 {probe.stopped = true}
	return .None
}

@(private)
calendar_opener_controls :: proc(t: ^testing.T, home: string, d_: rh.Native_Dispatch, reviews: ^cal.Review_Store, approval: ^cal.Review_Plan, a: mem.Allocator) {
	v := d_.view.(fp.Calendar_View)
	family, calendar_known := cal.saved_registry(v.selection)
	oauth, oauth_known := registry.find(google.SERVICE)
	if !testing.expect(t, calendar_known && oauth_known) {return}
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	peers: Calendar_Test_Peers
	hosts := [2]string{"www.googleapis.com", "oauth2.googleapis.com"}
	ports := [2]u16{1, 2}
	testing.expect(t, !transport.loopback_pair_init(&peers.pair, hosts, {0, 2}, &roots, &peers, nil, nil))
	testing.expect(t, !transport.loopback_pair_init(&peers.pair, hosts, {1, 0}, &roots, &peers, nil, nil))
	testing.expect(t, !transport.loopback_pair_init(&peers.pair, hosts, ports, nil, &peers, nil, nil))
	testing.expect(t, !transport.loopback_pair_init(&peers.pair, hosts, ports, &roots, nil, nil, nil))
	testing.expect(t, !transport.loopback_pair_init(&peers.pair, {hosts[0], hosts[0]}, ports, &roots, &peers, nil, nil))
	testing.expect(t, !transport.loopback_pair_init(&peers.pair, {hosts[0], ""}, ports, &roots, &peers, nil, nil))
	if !testing.expect(t, transport.loopback_pair_init(&peers.pair, hosts, ports, &roots, &peers,
		proc(_: rawptr, _: transport.Address, _: u16) {
			// This is a separate synchronous test with no allowed request. A dial
			// makes the test process fail even if a sandbox rejects the connect.
			posix._exit(46)
		}, nil)) {return}
	for allowed in ([2][]string{oauth.hosts, family.hosts}) {
		client: transport.Client
		defer transport.client_close(&client)
		if !testing.expect_value(t, workflow_client_open(nil, &client, allowed, context.allocator), transport.Code.None) {return}
		testing.expect(t, client.ready && len(client.options.hosts) == 1 && raw_data(client.options.hosts) == raw_data(allowed) &&
		               client.options.test == nil && !client.options.any_host && client.options.endpoint == nil)
		testing.expect(t, client.wipe.backing.procedure == context.allocator.procedure && client.wipe.backing.data == context.allocator.data)
	}
	unknown := [1]string{"ungranted.invalid"}
	refused: transport.Client
	defer transport.client_close(&refused)
	testing.expect_value(t, calendar_loopback_open(&peers, &refused, unknown[:], context.allocator), transport.Code.Invalid_Request)
	testing.expect_value(t, transport.loopback_pair_open(&peers.pair, &refused, unknown[:], context.allocator), transport.Code.Invalid_Request)
	testing.expect_value(t, calendar_loopback_open(&peers, &refused, hosts[:], context.allocator), transport.Code.Invalid_Request)
	empty_pair: transport.Loopback_Pair
	testing.expect_value(t, transport.loopback_pair_open(&empty_pair, &refused, family.hosts, context.allocator), transport.Code.Invalid_Request)
	if !testing.expect(t, !refused.ready && refused.allocator.procedure == nil) {return}

	Case :: struct {
		label: string,
		result: rh.Native_Result,
		calls, live_checks: int,
		opener: Workflow_Client_Open,
		fail_on: int,
		missing_ctx, invalid_binding, stopped, deny_live, expired: bool,
	}
	cases := [?]Case{
		{label = "binding refused before open", result = .Refused, opener = calendar_record_open, invalid_binding = true},
		{label = "inactive before open", result = .Stopped, opener = calendar_record_open, stopped = true},
		{label = "dispatch no longer live", result = .Stopped, live_checks = 1, opener = calendar_record_open, deny_live = true},
		{label = "dispatch deadline elapsed", result = .Stopped, live_checks = 1, opener = calendar_record_open, expired = true},
		{label = "nil opener", result = .Failed, live_checks = 1},
		{label = "missing peer", result = .Failed, live_checks = 1, opener = calendar_loopback_open, missing_ctx = true},
		{label = "OAuth initialization failed", result = .Failed, calls = 1, live_checks = 1, opener = calendar_record_open, fail_on = 1},
		{label = "API initialization failed", result = .Failed, calls = 2, live_checks = 1, opener = calendar_record_open, fail_on = 2},
		{label = "both initialized, stopped before acquisition", result = .Stopped, calls = 2, live_checks = 1, opener = calendar_record_open},
	}
	for row in cases {
		probe := Calendar_Open_Probe{t = t, peers = &peers, hosts = {oauth.hosts, family.hosts}, allocator = context.allocator,
			fail_on = row.fail_on, stopped = row.stopped, deny_live = row.deny_live}
		d := d_
		d.live_ctx = &probe
		d.active = proc(ctx: rawptr) -> bool {
			p := (^Calendar_Open_Probe)(ctx)
			return !p.stopped
		}
		d.live = proc(ctx: rawptr) -> bool {
			p := (^Calendar_Open_Probe)(ctx)
			p.live_checks += 1
			return !p.deny_live
		}
		if row.invalid_binding {d.service_binding[0] ~= 1}
		if row.expired {d.deadline = d.started}
		out := [4]u8{1, 2, 3, 4}
		before := out
		n, result := calendar_dispatch_at(home, &d, out[:], a, row.opener, nil if row.missing_ctx else rawptr(&probe))
		testing.expect_value(t, result, row.result)
		testing.expect(t, n == 0 && out == before && probe.calls == row.calls && probe.live_checks == row.live_checks, row.label)
		testing.expect(t, cal.review_unused(reviews, approval), "open path must leave claim and receipt absent")
	}
}

@(private)
calendar_saved_opener_contract :: proc(t: ^testing.T) {
	a := context.temp_allocator
	base := os.get_env("TMPDIR", a)
	if !testing.expect(t, base != "", "provide a private TMPDIR") {return}
	made, mkdir_err := os.make_directory_temp(base, "calendar-open-*", a)
	if !testing.expect(t, mkdir_err == nil) {return}
	defer testing.expect(t, os.remove_all(made) == nil)
	native, clone_err := strings.clone_to_cstring(made, a)
	if !testing.expect(t, clone_err == nil) {return}
	resolved: [posix.PATH_MAX + 1]u8
	if !testing.expect(t, posix.realpath(native, raw_data(resolved[:])) != nil) {return}
	home := string(cstring(&resolved[0]))
	app, created := approot.open(home, .App, true)
	if !testing.expect(t, created == .Ready) {return}
	defer testing.expect(t, posix.close(posix.FD(app)) == .OK)
	app_path: [approot.MAX_PATH]u8
	path, located := approot.locate(home, .App, app_path[:])
	if !testing.expect(t, located) {return}
	root, join_err := strings.concatenate({path, "/credentials"}, a)
	if !testing.expect(t, join_err == nil) {return}
	credentials, opened := auth.open(root, true)
	if !testing.expect_value(t, opened, auth.Status.Ok) {return}
	defer auth.close(&credentials)
	token, ok := secret.make_secret("synthetic-calendar-open-access")
	if !testing.expect(t, ok) {return}
	defer secret.destroy(&token)
	v := fp.Calendar_View{version = spec.VERSION, account = "calendar-open",
		selection = {id = .Delete, args = #partial {.Calendar = "primary", .Event = "fixture"}}}
	role, defined := google.scopes_for({.Calendar, .Writer})
	if !testing.expect(t, defined && len(role) == 3) {return}
	scopes, scope_err := strings.concatenate({role[0], " ", role[1], " ", role[2]}, a)
	if !testing.expect(t, scope_err == nil) {return}
	now := gmail_workflow_now(nil)
	_, seeded := auth.put(&credentials, google.SERVICE, v.account, {access = token, scopes = scopes, expires_at = now + 600})
	if !testing.expect_value(t, seeded, auth.Status.Ok) {return}
	store, ready := gmail_workflow_store_open(home)
	if !testing.expect(t, ready) {return}
	defer testing.expect(t, gmail_workflow_store_close(&store))
	sum, inspected := saved_google_account_inspect(&store.credentials, v.account, now)
	defer auth.summary_destroy(&sum)
	if !testing.expect(t, inspected == .Ok && calendar_summary_valid(v, sum)) {return}
	preview := rh.Native_Connector_Preview{snapshot = {authority = {0 = 1}, id = "calendar-open", sequence = 1},
		step = "use", source = {0 = 2}, instance = {0 = 3}}
	prepared, prepare := cal.prepare_saved(v.selection, v.account, a)
	if !testing.expect_value(t, prepare, cal.Status.Ok) {return}
	subject := calendar_subject(v, preview, cal.saved_request_digest(&prepared), calendar_binding(v, &store, sum.login))
	subject.operation = "calendar.delete"
	frozen, freeze := cal.freeze_saved(&prepared, a)
	if !testing.expect_value(t, freeze, cal.Status.Ok) {return}
	reviews: cal.Review_Store
	if !testing.expect(t, cal.review_open(store.app, true, &reviews)) {return}
	defer testing.expect(t, cal.review_close(&reviews))
	approval, saved := cal.review_save(&reviews, subject, &frozen, now)
	if !testing.expect(t, saved) {return}
	id: [32]u8
	confirmation: [64]u8
	grant := rh.Calendar_Grant{operation = .Delete, account = v.account,
		apply = cal.review_hex(approval.id[:], id[:]), confirm = cal.review_hex(approval.confirmation[:], confirmation[:])}
	binding, bound := calendar_bind_at(home, v, &grant, preview, true)
	if !testing.expect(t, bound) {return}
	native_grant := rh.Native_Grant{service = grant}
	cancel: rh.Native_Cancel
	started := time.tick_now()
	d := rh.Native_Dispatch{op = .Calendar, view = v, grant = &native_grant, cancel = &cancel,
		started = started, deadline = time.tick_add(started, 120*time.Second), service_binding = binding,
		connector = {preview = preview, policy = {0 = 4}, device = 1, inode = 1, ticket = {run_id = 1, serial = 1}}}
	calendar_opener_controls(t, home, d, &reviews, &approval, a)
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
	calendar_saved_opener_contract(t)
}
