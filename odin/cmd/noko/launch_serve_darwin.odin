#+build darwin
package main

// Launch mode of `noko workflow serve`:
//
//   noko workflow serve --launch N --store ROOT --once [--max-steps K] [--deadline-ms D] [GRANT] FILE
//
// One authenticated loopback GraphQL mutation that starts the one workflow run
// the operator named, through the production durable runhost path. Everything
// that selects the run (id, store, file, budget, grants) is on argv and frozen
// before the listener binds. The client can only assert the id. See
// docs/migration/noko-graphql-launch.md.
//
// Order: the signal and 61 second backstop, the read-only launch intent, the
// stdin token, the mount check, the listener and announcement, then one
// transport attempt. The launchgate decides every right: prepared before bind,
// published once the announcement is written, begun at the one attempt,
// identified by the bearer, admitted by authorize, committed inside runhost
// under the store owner and settled when the transport returns. Nothing here
// opens a store entry itself.

import "core:mem"
import "core:time"
import pdfcli "../../pdfcli"
import lg "../../launchgate"
import runhost "../../runhost"
import rs "../../runtimesession"
import flowapi "../../flowapi"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

LAUNCH_ROOT_FIELD :: "launchWorkflow"
// The pinned engine refuses a schema with no query root. This sentinel only
// satisfies the mount. authorize denies every query before resolution.
LAUNCH_SENTINEL_FIELD :: "launchUnavailable"

LAUNCH_SERVE_USAGE :: "usage: noko workflow serve --launch N --store ROOT --once [--max-steps K] [--deadline-ms D] [GRANT] FILE\n"
LAUNCH_SERVE_HELP :: `usage: noko workflow serve --launch N --store ROOT --once [--max-steps K] [--deadline-ms D] [GRANT] FILE
Serve one authenticated launch of the saved workflow FILE on 127.0.0.1 over
GraphQL. This writes a new durable run N under the private store ROOT and, with
a grant, may run a local agent. N is a positive decimal that was never used.
ROOT and FILE are absolute private paths. A grant is a durable run grant exactly
as noko workflow run accepts it and is the launcher's consent. Nothing else
selects a path, budget, route, model or identity. stdin carries exactly 64
lowercase hex characters and one LF, then EOF. The request sends it as
"Authorization: Bearer <secret>". On success stdout receives one line,
http://127.0.0.1:PORT/graphql. Exactly one request is served, the server stops
after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.
Mutation: mutation { launchWorkflow(runId: "N") { sessionId revision waiting cause } }
runId must equal N. The reply holds decimal strings, a waiting flag and the CLI
cause when the run ended. A failed launch answers with the RESOLVER error and
null data. After any doubt do not retry. Inspect with noko workflow status and
noko session status --output json.
`

Launch_Options :: struct {
	req: runhost.Request,
	catalog_mode, read, source, mixed_gather: bool,
}

// FILE-only compatibility boundary for executeWorkflow.
launch_serve_parse :: proc(tail: []string) -> (req: runhost.Request, help: bool, ok: bool) {
	options, show_help, parsed := launch_options_parse(tail)
	if !parsed || options.catalog_mode || options.mixed_gather || options.req.has_snapshot || options.read || options.source { return {}, false, false }
	if show_help { return {}, true, true }
	if options.req.file == "" { return {}, false, false }
	return options.req, false, true
}

LAUNCH_MIXED_HELP :: `usage: noko workflow serve --launch N --store ROOT --once --mixed-gather --commands WORK --plugins WORK --workflows DEFS --authorize-launch FILE
Launch one pinned mixed Batch and Gather on loopback with a repeatable local
command and a pinned workflow containing a nonrepeatable JSON plugin. FILE
is private and WORK is an owned mode-0700 directory. Supply both grants and
the definitions directory before binding.
Use the bearer and launchWorkflow mutation from workflow serve --launch --help.
After a lost reply, inspect the run first. The local owner can resume with
noko workflow resume --store ROOT --run-id N --commands WORK --plugins WORK --authorize-launch
Resume uses the saved child definition and cannot launch a replacement child.
`

@(private = "file")
launch_mixed_help :: proc(tail: []string) -> bool {
	return len(tail) == 3 && tail[0] == "--launch" && tail[1] == "--mixed-gather" && tail[2] == "--help"
}

launch_options_parse :: proc(tail: []string) -> (options: Launch_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--launch" && tail[1] == "--help" { return {}, true, true }
	if launch_mixed_help(tail) { return {mixed_gather = true}, true, true }
	if len(tail) < 6 || tail[0] != "--launch" || tail[2] != "--store" || tail[4] != "--once" { return {}, false, false }
	rest := tail[5:]
	if len(rest) > 32 { return {}, false, false }
	mixed := rest[0] == "--mixed-gather"
	if mixed {
		if len(rest) != 9 || rest[1] != "--commands" || rest[3] != "--plugins" ||
		   rest[5] != "--workflows" || rest[7] != "--authorize-launch" || rest[2] != rest[4] {
			return {}, false, false
		}
		rest = rest[1:]
	}
	catalog_mode := len(rest) >= 4 && rest[0] == "--read" && rest[1] == "--source" && rest[2] == "--catalog-snapshot"
	if catalog_mode { rest = rest[2:] }
	argv: [36]string
	argv[0], argv[1], argv[2], argv[3] = "--store", tail[3], "--run-id", tail[1]
	for tok, i in rest {
		if tok == "--mixed-gather" || tok == "--help" || tok == "--allow-model" || tok == "--once" || tok == "--launch" || tok == "--store" || tok == "--run-id" {
			return {}, false, false
		}
		argv[4 + i] = tok
	}
	parsed, kind := runhost.parse_request("run", argv[:4 + len(rest)])
	if kind != .Ok || parsed.op != .Run { return {}, false, false }
	if catalog_mode != parsed.has_snapshot { return {}, false, false }
	if catalog_mode {
		if !runhost.catalog_launch_request_valid(parsed) { return {}, false, false }
	} else if parsed.file == "" {
		return {}, false, false
	}
	return {req = parsed, catalog_mode = catalog_mode, mixed_gather = mixed, read = catalog_mode && tail[5] == "--read", source = catalog_mode && tail[6] == "--source"}, false, true
}

Launch_Schema :: struct {
	result_fields: [4]gql.Field_Def,
	types:         [1]gql.Type_Def,
	args:          [1]gql.Input_Field,
	queries:       [1]gql.Root,
	mutations:     [1]gql.Root,
	schema:        gql.Schema,
}

// Keep this at a stable address for the whole run.
Launch_Server :: struct {
	session:   rs.Runtime_Session,
	gate:      lg.Gate,
	schema:    Launch_Schema,
	principal: u8, // its address is the one launch principal of this host
	req:       runhost.Request,
	intent:    runhost.Launch_Intent,
	catalog_mode: bool,
	catalog:   Catalog_Launch_Server,
	entries:   int, // resolver entries for the launch root
	launches:  int, // calls into runhost.launch_execute
	start:     time.Tick, // host start, for the 60 second lifetime
}

LAUNCH_LIFETIME :: 60 * time.Second

// False once the host lifetime is spent. Passed to runhost so an active run is
// cancelled cooperatively before the 61 second hard alarm.
launch_live :: proc(ctx: rawptr) -> bool {
	server := cast(^Launch_Server)ctx
	return server != nil && catalog_serve_stopped() == 0 && time.tick_since(server.start) < LAUNCH_LIFETIME
}

Launch_Serve :: struct {
	server:     Launch_Server,
	using shot: Oneshot,
}

launch_principal :: proc(server: ^Launch_Server) -> rawptr {
	return rawptr(&server.principal)
}

launch_limits :: proc() -> gql.Limits {
	limits := flowapi.service_limits()
	limits.root_fields = 1
	return limits
}

launch_schema_init :: proc(s: ^Launch_Schema) {
	s^ = {}
	s.result_fields = {
		{name = "sessionId", type = gql.ty_nn("String")},
		{name = "revision", type = gql.ty_nn("String")},
		{name = "waiting", type = gql.ty_nn("Boolean")},
		{name = "cause", type = gql.ty("String")},
	}
	s.types = {{name = "LaunchResult", kind = .Object, fields = s.result_fields[:]}}
	s.args = {{name = "runId", type = gql.ty_nn("String")}}
	s.queries = {{name = LAUNCH_SENTINEL_FIELD, result = gql.ty("Boolean"), resolve = launch_resolve}}
	s.mutations = {{name = LAUNCH_ROOT_FIELD, args = s.args[:], result = gql.ty_nn("LaunchResult"), resolve = launch_resolve}}
	s.schema = {types = s.types[:], queries = s.queries[:], mutations = s.mutations[:]}
}

// The mount check behind rs_prepare: the pinned engine accepts the schema and
// it has exactly the sentinel query root and the one launch mutation root.
launch_mount_ok :: proc(ctx: rawptr) -> bool {
	server := cast(^Launch_Server)ctx
	s := &server.schema.schema
	if len(s.queries) != 1 || s.queries[0].name != LAUNCH_SENTINEL_FIELD { return false }
	if len(s.mutations) != 1 || s.mutations[0].name != LAUNCH_ROOT_FIELD { return false }
	_, err := gql.mount(server.schema.schema, launch_authorize, rawptr(server), launch_limits())
	return err == .None
}

// Only this host's principal, the mutation kind and the one launch root pass.
// Every query, the sentinel included, is denied before resolution.
@(private = "file")
launch_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Launch_Server)host
	if server == nil { return .Deny }
	allowed := principal != nil && principal == launch_principal(server) && kind == .Mutation && field == LAUNCH_ROOT_FIELD
	if !allowed || (server.catalog_mode && !launch_catalog_rights(&server.catalog, principal)) {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	if !rs.rs_check(&server.session, true) || !lg.lg_admit(&server.gate, true) { return .Deny }
	return .Allow
}

launch_project :: proc(report: runhost.Launch_Report, arena: mem.Allocator) -> (gql.Value, bool) {
	id, id_ok := runtime_decimal(report.session_id, arena)
	revision, rev_ok := runtime_decimal(report.revision, arena)
	fields, fields_err := make([]gql.Field_Value, 4, arena)
	if !id_ok || !rev_ok || fields_err != nil { return {}, false }
	fields[0] = {name = "sessionId", value = gql.v_str(id)}
	fields[1] = {name = "revision", value = gql.v_str(revision)}
	fields[2] = {name = "waiting", value = gql.v_bool(report.waiting)}
	fields[3] = {name = "cause", value = gql.v_null()}
	if report.terminal {
		cause, cause_err := make([]u8, len(report.cause), arena)
		if cause_err != nil { return {}, false }
		copy(cause, report.cause)
		fields[3].value = gql.v_str(string(cause))
	}
	return gql.v_obj(fields), true
}

// The only entry to the launch. The sentinel and any other pair are Failed and
// touch neither the right nor the host. The one transport grant is consumed
// before the id assertion, and runhost commits the right under the store owner.
@(private = "file")
launch_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Launch_Server)host
	if server == nil || principal == nil || principal != launch_principal(server) || kind != .Mutation || field != LAUNCH_ROOT_FIELD {
		return {}, .Failed
	}
	if server.catalog_mode && !launch_catalog_rights(&server.catalog, principal) { return {}, .Failed }
	if !rs.rs_dispatch(&server.session) { return {}, .Failed }
	server.entries += 1
	if server.catalog_mode { catalog_run_count("resolver") }
	id := server.catalog.intent.req.run_id if server.catalog_mode else server.req.run_id
	want, want_ok := runtime_decimal(id, arena)
	got, got_ok := gql.value_get(args, "runId")
	if !want_ok || !got_ok || got.kind != .String || got.s != want {
		_ = rs.rs_settle(&server.session, false)
		return {}, .Failed
	}
	server.launches += 1
	report: runhost.Launch_Report
	if server.catalog_mode {
		report = launch_catalog_execute(server, principal)
	} else {
		report = runhost.launch_execute(&server.intent, &server.gate, launch_live, rawptr(server), context.allocator)
	}
	value: gql.Value
	projected := false
	if report.ok { value, projected = launch_project(report, arena) }
	if !rs.rs_settle(&server.session, report.ok && projected) || !report.ok || !projected { return {}, .Failed }
	return value, .None
}

launch_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Launch_Server)ctx
	if server == nil || principal == nil || principal != launch_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	lim := limits
	lim.root_fields = min(lim.root_fields, 1)
	mounted, err := gql.mount(server.schema.schema, launch_authorize, rawptr(server), lim)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	return gql.execute_single_json(&mounted, principal, body, lim, allocator)
}

// Spend the one attempt, then identify only the launch bearer for this authority.
launch_serve_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Launch_Serve)ctx
	if serve == nil { return nil, false }
	serve.session = &serve.server.session
	serve.principal = launch_principal(&serve.server)
	// A stopped or spent gate identifies nobody.
	if !lg.lg_begin(&serve.server.gate) { return nil, false }
	// A browser sends Origin. The launcher is never a browser, so refuse it.
	for header in headers {
		if catalog_serve_fold_equal(header.name, "origin") { return nil, false }
	}
	principal, ok := oneshot_identify(&serve.shot, headers, arena)
	if !ok || !lg.lg_identify(&serve.server.gate, true) { return nil, false }
	return principal, true
}

// Publish the one right only after the announcement line was written.
launch_serve_announced :: proc(ctx: rawptr) -> bool {
	serve := cast(^Launch_Serve)ctx
	return serve != nil && lg.lg_publish(&serve.server.gate, true)
}

// Settle the gate in the only order it accepts, then release orderly. A right
// that was never committed is invalidated first and can never be used again.
@(private = "file")
launch_gate_close :: proc(gate: ^lg.Gate) {
	if gate.phase == .Prepared { _ = lg.lg_publish(gate, false) }
	_ = lg.lg_stop(gate)
	_ = lg.lg_invalidate(gate)
	_ = lg.lg_finish(gate)
	_ = lg.lg_settle(gate)
	_ = lg.lg_release(gate)
}

launch_serve_close :: proc(serve: ^Launch_Serve) {
	launch_gate_close(&serve.server.gate)
	oneshot_close(&serve.shot, &serve.server.session)
	_ = launch_catalog_close(&serve.server.catalog)
	serve.server.schema = {}
}

// Entry for argv after `workflow serve` when it begins with --launch.
launch_serve_main :: proc(tail: []string) -> int {
	options, help, ok := launch_options_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, LAUNCH_SERVE_USAGE)
		return 2
	}
	if help {
		guide := LAUNCH_MIXED_HELP if options.mixed_gather else LAUNCH_SERVE_HELP
		return 0 if pdfcli.write_all(.Out, guide) else 1
	}
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	return launch_serve_run(options, start)
}

@(private = "file")
launch_serve_run :: proc(options: Launch_Options, start: time.Tick) -> int {
	serve: Launch_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	serve.server.req = options.req
	serve.server.catalog_mode = options.catalog_mode
	serve.server.start = start
	lg.lg_init(&serve.server.gate)
	rs.rs_init(&serve.server.session)
	launch_schema_init(&serve.server.schema)
	defer launch_serve_close(&serve)
	// The read-only intent comes first. A refusal exits with no endpoint.
	prepared := false
	if options.catalog_mode {
		prepared = launch_catalog_prepare(&serve.server, options)
	} else if options.mixed_gather {
		intent, code := runhost.launch_mixed_prepare(options.req, context.allocator)
		serve.server.intent = intent
		prepared = code == ""
	} else {
		intent, code := runhost.launch_prepare(options.req, context.allocator)
		serve.server.intent = intent
		prepared = code == ""
	}
	if !prepared {
		_ = lg.lg_prepare(&serve.server.gate, false)
		return catalog_serve_fail("operands", 1)
	}
	_ = lg.lg_prepare(&serve.server.gate, true)
	serve.session = &serve.server.session
	serve.principal = launch_principal(&serve.server)
	serve.announced, serve.announced_ctx = launch_serve_announced, rawptr(&serve)
	return oneshot_run(
		&serve.shot, &serve.server.session, launch_mount_ok, rawptr(&serve.server),
		launch_server_execute_proc, rawptr(&serve.server), launch_serve_identify, rawptr(&serve),
		launch_limits(), start,
	)
}
