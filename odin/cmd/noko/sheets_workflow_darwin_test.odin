#+test
#+build darwin
package main

import "core:crypto/cert_store"
import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import http "../../../vendor/odin-http-client/odin/http"
import approot "../../approot"
import auth "../../connectors/auth"
import google "../../connectors/google"
import office "../../connectors/googledocs"
import spec "../../connectors/googledocs/spec"
import review "../../connectors/productivityreview"
import registry "../../connectors/registry"
import secret "../../connectors/secret"
import transport "../../connectors/transport"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
Sheets_Test_Peer :: struct {
	pair: transport.Loopback_Pair,
	cut_after_claim: bool,
}

@(private)
sheets_loopback_open :: proc(ctx: rawptr, client: ^transport.Client, hosts: []string, allocator: mem.Allocator) -> transport.Code {
	if ctx == nil || len(hosts) != 1 ||
	   hosts[0] != spec.SHEETS_HOST && hosts[0] != "oauth2.googleapis.com" {return .Invalid_Request}
	peer := (^Sheets_Test_Peer)(ctx)
	return transport.loopback_pair_open(&peer.pair, client, hosts, allocator)
}

@(private)
sheets_test_dispatch :: proc(ctx: rawptr, dispatch: ^rh.Native_Dispatch, out: []u8, allocator: mem.Allocator) -> (int, rh.Native_Result) {
	if dispatch == nil || dispatch.op != .Sheets {return 0, .Refused}
	return sheets_workflow_dispatch(dispatch, out, allocator, sheets_loopback_open, ctx)
}

// The Python journey supplies only private descriptors and TLS material. The
// actual catalog host, grant selection, bind callback and journal still run.
@(test)
sheets_saved_loopback_workflow :: proc(t: ^testing.T) {
	command := os.get_env("SHEETS_TEST_WORKFLOW", context.allocator)
	defer delete(command)
	if command == "" {
		sheets_saved_opener_contract(t)
		return
	}
	args, split := strings.split(command, "\n", context.allocator)
	if !testing.expect(t, split == nil) {return}
	defer delete(args)
	if !testing.expect(t, len(args) >= 2) {return}
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	ports: [2]u16
	for name, i in ([2]string{"SHEETS_TEST_API_PORT", "SHEETS_TEST_TOKEN_PORT"}) {
		port_text := os.get_env(name, context.allocator)
		defer delete(port_text)
		port, valid := strconv.parse_u64(port_text)
		if !testing.expect(t, valid && port != 0 && port <= u64(max(u16))) {return}
		ports[i] = u16(port)
	}
	for name in ([2]string{"SHEETS_TEST_API_CA", "SHEETS_TEST_TOKEN_CA"}) {
		path := os.get_env(name, context.allocator)
		defer delete(path)
		pem, read := os.read_entire_file(path, context.allocator)
		if !testing.expect(t, read == nil) {return}
		defer delete(pem)
		if !testing.expect(t, cert_store.append_pem(&roots, pem) == nil) {return}
	}
	cut := os.get_env("SHEETS_TEST_CUT_AFTER_CLAIM", context.allocator)
	defer delete(cut)
	peer := Sheets_Test_Peer{cut_after_claim = cut == "1"}
	if !testing.expect(t, transport.loopback_pair_init(&peer.pair,
		{spec.SHEETS_HOST, "oauth2.googleapis.com"}, ports, &roots, &peer, nil,
		proc(ctx: rawptr) {
			p := (^Sheets_Test_Peer)(ctx)
			if p.cut_after_claim {posix._exit(42)}
		})) {return}
	config: Public_Workflow_Config
	adapter := public_workflow_adapter(&config)
	defer public_workflow_config_release(&config)
	if !testing.expect(t, adapter.services.bind == service_workflow_bind &&
	                      adapter.services.run == service_workflow_run) {return}
	// lifetime: args, config, peer, pair and roots survive cancellation, the
	// last callback, guard and physical worker joins, and both client closes.
	// The deliberate _exit cut terminates the process before deferred cleanup.
	adapter.services.ctx, adapter.services.run = &peer, sheets_test_dispatch
	adapter.gmail = {}
	adapter.run = proc(_: rawptr, _: ^rh.Native_Dispatch, _: []u8, _: mem.Allocator) -> (int, rh.Native_Result) {
		return 0, .Refused
	}
	code := gmail_draft_fixture_main(args, adapter)
	_ = fmt.eprintf("SHEETS_WORKFLOW_EXIT=%d\n", code)
}

@(private)
Sheets_Open_Probe :: struct {
	t: ^testing.T,
	peer: ^Sheets_Test_Peer,
	oauth_hosts: []string,
	allocator: mem.Allocator,
	first_address: uintptr,
	calls, fail_on, live_checks: int,
	stopped, deny_live, stop_at_execution: bool,
}

@(private)
sheets_record_open :: proc(ctx: rawptr, client: ^transport.Client, hosts: []string, allocator: mem.Allocator) -> transport.Code {
	p := (^Sheets_Open_Probe)(ctx)
	p.calls += 1
	if !testing.expect(p.t, p.calls <= 2 && client != nil && len(hosts) == 1) {return .Invalid_Request}
	address := uintptr(rawptr(client))
	if p.calls == 1 {
		if !testing.expect(p.t, raw_data(hosts) == raw_data(p.oauth_hosts) && hosts[0] == "oauth2.googleapis.com",
		                   "OAuth opens first with the registry host slice") {return .Invalid_Request}
		// Compare address tokens while both clients exist. Neither pointer escapes.
		p.first_address = address
	} else if !testing.expect(p.t, address != p.first_address && hosts[0] == spec.SHEETS_HOST &&
	                          raw_data(hosts) != raw_data(p.oauth_hosts), "Sheets opens second in distinct storage") {
		return .Invalid_Request
	}
	if !testing.expect(p.t, allocator.procedure == p.allocator.procedure && allocator.data == p.allocator.data,
	                   "the opener receives the context allocator") ||
	   !testing.expect(p.t, !client.ready && client.allocator.procedure == nil, "each client starts empty") {
		return .Invalid_Request
	}
	code := sheets_loopback_open(p.peer, client, hosts, allocator)
	if !testing.expect_value(p.t, code, transport.Code.None) {return code}
	if !testing.expect(p.t, client.ready && raw_data(client.options.hosts) == raw_data(hosts) &&
	                   len(client.options.hosts) == 1 && client.options.test != nil &&
	                   !client.options.any_host && client.options.endpoint == nil &&
	                   client.wipe.backing.procedure == allocator.procedure && client.wipe.backing.data == allocator.data) {
		return .Invalid_Request
	}
	if p.calls == p.fail_on {return .Memory}
	// Both real opens succeeded. Stop before acquisition on the offline path.
	// The nonempty journey exercises successful execution and both crash cuts.
	if p.calls == 2 {p.stopped = true}
	return .None
}

@(private)
sheets_open_controls :: proc(t: ^testing.T, dispatch: rh.Native_Dispatch, reviews: ^review.Store,
                             subject: review.Subject, approval: review.Approval, a: mem.Allocator) {
	oauth, registered := registry.find(google.SERVICE)
	if !testing.expect(t, registered && len(oauth.hosts) == 1 && oauth.hosts[0] == "oauth2.googleapis.com") {return}
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	peer: Sheets_Test_Peer
	hosts := [2]string{spec.SHEETS_HOST, "oauth2.googleapis.com"}
	ports := [2]u16{1, 2}
	testing.expect(t, !transport.loopback_pair_init(&peer.pair, hosts, {0, 2}, &roots, &peer, nil, nil))
	testing.expect(t, !transport.loopback_pair_init(&peer.pair, hosts, {1, 0}, &roots, &peer, nil, nil))
	testing.expect(t, !transport.loopback_pair_init(&peer.pair, hosts, ports, nil, &peer, nil, nil))
	if !testing.expect(t, transport.loopback_pair_init(&peer.pair, hosts, ports, &roots, &peer,
		proc(_: rawptr, _: transport.Address, _: u16) {
			// No request is allowed in the offline controls, even to loopback.
			posix._exit(46)
		}, nil)) {return}

	sheet_host := [1]string{spec.SHEETS_HOST}
	for allowed in ([2][]string{oauth.hosts, sheet_host[:]}) {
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
	testing.expect_value(t, sheets_loopback_open(&peer, &refused, unknown[:], context.allocator), transport.Code.Invalid_Request)
	testing.expect_value(t, transport.loopback_pair_open(&peer.pair, &refused, unknown[:], context.allocator), transport.Code.Invalid_Request)
	testing.expect_value(t, sheets_loopback_open(&peer, &refused, hosts[:], context.allocator), transport.Code.Invalid_Request)
	empty: Sheets_Test_Peer
	testing.expect_value(t, sheets_loopback_open(&empty, &refused, sheet_host[:], context.allocator), transport.Code.Invalid_Request)
	if !testing.expect(t, !refused.ready && refused.allocator.procedure == nil) {return}

	wrong := dispatch
	wrong.op = .Calendar
	out := [4]u8{1, 2, 3, 4}
	before := out
	n, result := sheets_test_dispatch(nil, nil, out[:], a)
	testing.expect(t, n == 0 && result == .Refused && out == before)
	n, result = sheets_test_dispatch(nil, &wrong, out[:], a)
	testing.expect(t, n == 0 && result == .Refused && out == before)

	Case :: struct {
		label: string,
		result: rh.Native_Result,
		calls, live_checks, fail_on: int,
		opener: Workflow_Client_Open,
		wrong_grant, invalid_binding, stopped, deny_live, expired, missing_peer, production: bool,
	}
	cases := [?]Case{
		{label = "wrong grant refused before open", result = .Refused, opener = sheets_record_open, wrong_grant = true},
		{label = "binding refused before open", result = .Refused, opener = sheets_record_open, invalid_binding = true},
		{label = "inactive before open", result = .Stopped, opener = sheets_record_open, stopped = true},
		{label = "stop still precedes a nil opener", result = .Stopped, stopped = true},
		{label = "dispatch no longer live", result = .Refused, live_checks = 1, opener = sheets_record_open, deny_live = true},
		{label = "dispatch deadline elapsed", result = .Stopped, opener = sheets_record_open, expired = true},
		{label = "nil opener", result = .Failed, live_checks = 1},
		{label = "missing peer", result = .Failed, live_checks = 1, missing_peer = true},
		{label = "failure after OAuth initialization", result = .Failed, calls = 1, live_checks = 1, opener = sheets_record_open, fail_on = 1},
		{label = "failure after Sheets initialization", result = .Failed, calls = 2, live_checks = 1, opener = sheets_record_open, fail_on = 2},
		{label = "both initialized before stop", result = .Stopped, calls = 2, live_checks = 1, opener = sheets_record_open},
		{label = "shipping adapter stops before acquisition", result = .Stopped, live_checks = 2, production = true},
	}
	for row in cases {
		probe := Sheets_Open_Probe{t = t, peer = &peer, oauth_hosts = oauth.hosts, allocator = context.allocator,
			fail_on = row.fail_on, stopped = row.stopped, deny_live = row.deny_live, stop_at_execution = row.production}
		d := dispatch
		grant := dispatch.grant^
		if row.wrong_grant {
			scoped := &grant.service.(rh.Sheets_Grant)
			scoped.account = "other-account"
			d.grant = &grant
		}
		d.live_ctx = &probe
		d.active = proc(ctx: rawptr) -> bool {
			p := (^Sheets_Open_Probe)(ctx)
			return !p.stopped
		}
		d.live = proc(ctx: rawptr) -> bool {
			p := (^Sheets_Open_Probe)(ctx)
			p.live_checks += 1
			if p.stop_at_execution && p.live_checks == 2 {
				p.stopped = true
				return false
			}
			return !p.deny_live
		}
		if row.invalid_binding {d.service_binding[0] ~= 1}
		if row.expired {d.deadline = d.started}
		out = before
		if row.production {
			n, result = service_workflow_run(nil, &d, out[:], a)
		} else if row.missing_peer {
			n, result = sheets_test_dispatch(nil, &d, out[:], a)
		} else {
			n, result = sheets_workflow_dispatch(&d, out[:], a, row.opener, &probe)
		}
		testing.expect_value(t, result, row.result)
		testing.expect(t, n == 0 && out == before && probe.calls == row.calls && probe.live_checks == row.live_checks, row.label)
		checked, ready := review.inspect(reviews, approval.id, subject, true, sheets_now(nil))
		testing.expect(t, ready && checked == approval, "claim and receipt must remain absent")
	}
}

// Run the offline controls serially. The command's HOME lookup must see this
// test's new private directory for the entire bind and dispatch.
@(private)
sheets_saved_opener_contract :: proc(t: ^testing.T) {
	a := context.temp_allocator
	base := os.get_env("TMPDIR", a)
	if !testing.expect(t, strings.has_prefix(base, "/"), "provide a private TMPDIR") {return}
	made, mkdir_err := os.make_directory_temp(base, "sheets-open-*", a)
	if !testing.expect(t, mkdir_err == nil) {return}
	defer testing.expect(t, os.remove_all(made) == nil)
	native, clone_err := strings.clone_to_cstring(made, a)
	if !testing.expect(t, clone_err == nil) {return}
	resolved: [posix.PATH_MAX + 1]u8
	if !testing.expect(t, posix.realpath(native, raw_data(resolved[:])) != nil) {return}
	home := string(cstring(&resolved[0]))
	previous, had_home := os.lookup_env_alloc("HOME", a)
	if !testing.expect(t, os.set_env("HOME", home) == nil) {return}
	defer {
		if had_home {testing.expect(t, os.set_env("HOME", previous) == nil)}
		else {testing.expect(t, os.unset_env("HOME"))}
	}

	app, created := approot.open(home, .App, true)
	if !testing.expect(t, created == .Ready) {return}
	defer testing.expect(t, posix.close(posix.FD(app)) == .OK)
	path_buf: [approot.MAX_PATH]u8
	path, located := approot.locate(home, .App, path_buf[:])
	if !testing.expect(t, located) {return}
	root, joined := strings.concatenate({path, "/credentials"}, a)
	if !testing.expect(t, joined == nil) {return}
	credentials, opened := auth.open(root, true)
	if !testing.expect_value(t, opened, auth.Status.Ok) {return}
	defer auth.close(&credentials)
	token, made_token := secret.make_secret("synthetic-sheets-open-access")
	if !testing.expect(t, made_token) {return}
	defer secret.destroy(&token)
	view := fp.Sheets_View{version = spec.VERSION, account = "sheets-open", operation = .Spreadsheet_Create,
		options = #partial {.Title = "Opener regression"}, present = {.Title}}
	scopes, defined := google.scopes_for({.Sheets, .Writer})
	if !testing.expect(t, defined && len(scopes) == 1) {return}
	now := sheets_now(nil)
	_, seeded := auth.put(&credentials, google.SERVICE, view.account, {access = token, scopes = scopes[0], expires_at = now + 600})
	if !testing.expect_value(t, seeded, auth.Status.Ok) {return}

	account, ready := sheets_account_open(home, view.account, view.operation)
	if !testing.expect(t, ready) {return}
	defer testing.expect(t, gmail_workflow_store_close(&account.store))
	preview := rh.Native_Connector_Preview{snapshot = {authority = {0 = 1}, id = "sheets-open", sequence = 1},
		step = "use", source = {0 = 2}, instance = {0 = 3}}
	input: office.Saved_Input
	defer testing.expect(t, office.saved_input_close(&input))
	prepared, status := sheets_prepare(view, "", {}, &input, a)
	if !testing.expect_value(t, status, office.Status.Ok) {return}
	defer office.prepared_destroy(&prepared)
	headers: [4]http.Field
	scratch: [80]u8
	request, projected := office.saved_request(&prepared, &headers, &scratch)
	if !testing.expect(t, projected) {return}
	subject, valid := sheets_subject(&account, view, "", preview, request)
	if !testing.expect(t, valid) {return}
	reviews, review_ready := review.open_at(account.store.app, true)
	if !testing.expect(t, review_ready) {return}
	defer testing.expect(t, review.close(&reviews))
	approval, saved := review.save(&reviews, subject, {request.body, request.upload}, now)
	if !testing.expect(t, saved) {return}
	id, id_err := hex.encode(approval.id[:], a)
	if !testing.expect(t, id_err == nil) {return}
	confirmation, confirm_err := hex.encode(approval.confirmation[:], a)
	if !testing.expect(t, confirm_err == nil) {return}
	grant := rh.Native_Grant{service = rh.Sheets_Grant{operation = view.operation, account = view.account,
		apply = string(id), confirm = string(confirmation)}}
	binding, bound := service_workflow_bind(nil, .Sheets, view, &grant.service, preview, true)
	if !testing.expect(t, bound) {return}
	cancel: rh.Native_Cancel
	started := time.tick_now()
	dispatch := rh.Native_Dispatch{op = .Sheets, view = view, grant = &grant, cancel = &cancel,
		started = started, deadline = time.tick_add(started, 120*time.Second), service_binding = binding,
		connector = {preview = preview, policy = {0 = 4}, device = 1, inode = 1, ticket = {run_id = 1, serial = 1}}}
	sheets_open_controls(t, dispatch, &reviews, subject, approval, a)
}
