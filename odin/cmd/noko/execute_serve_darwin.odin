#+build darwin
package main

// `noko workflow serve --execute-workflow N`: the typed executeWorkflow mutation
// over the same gate, one-attempt transport and runhost launch path as --launch.
// See docs/migration/noko-execute-and-rerun-compatibility.md.

import "core:mem"
import "core:strings"
import "core:time"
import pdfcli "../../pdfcli"
import lg "../../launchgate"
import runhost "../../runhost"
import rs "../../runtimesession"
import tr "../../typedrun"
import dr "../../directrun"
import lv "../../launchvalues"
import gql "../../../vendor/odin-graphql/graphql"

EXECUTE_FIELD :: "executeWorkflow"
EXECUTE_SENTINEL :: "executeUnavailable"

EXECUTE_SERVE_USAGE :: "usage: noko workflow serve --execute-workflow N --workflow-name NAME --workflow-id ID --store ROOT --once [--max-steps K] [--deadline-ms D] [LAUNCH VALUES] [GRANT] FILE\n"
EXECUTE_SERVE_HELP :: EXECUTE_SERVE_USAGE + `Serve one authenticated GraphQL executeWorkflow mutation on 127.0.0.1 for the
saved workflow FILE. N, ROOT, FILE, GRANT and the stdin token are as for
--launch. NAME and ID are bound to the admitted source digest in ROOT.
Mutation: executeWorkflow(input: {workflowName: "NAME"}) { workflowExecutionId sessionId status exitCode }
input.maxSteps may only assert --max-steps and options.entryStep the entry step.
LAUNCH VALUES accepts the durable file controls of noko run. The authorized
request can assert only the exact values supplied by this host.
Without local bindings, runtimeVariables and nodePatch must be empty.
Additional unbound overrides are refused before any write.
`

Execute_Schema :: struct {
	input_fields:   [12]gql.Input_Field,
	stall_fields:   [9]gql.Input_Field,
	option_fields:  [1]gql.Input_Field,
	strategies:     [2]string,
	payload_fields: [4]gql.Field_Def,
	types:          [6]gql.Type_Def,
	args:           [2]gql.Input_Field,
	queries:        [1]gql.Root,
	mutations:      [1]gql.Root,
	schema:         gql.Schema,
}

Execute_Run_Proc :: #type proc(ctx: rawptr, intent: ^runhost.Launch_Intent, gate: ^lg.Gate, live: runhost.Launch_Live_Proc, live_ctx: rawptr) -> runhost.Launch_Report

// Keep this at a stable address for the whole run.
Execute_Host :: struct {
	using serve:   Launch_Serve,
	schema:        Execute_Schema,
	name:          string, // borrows argv
	has_local_max: bool,
	facts:         tr.Execute_Facts,
	measurements:  [2]tr.Execute_Measurement,
	probe_pass:    int,
	probe_calls:   int,
	status:        string, // the outcome the probe encodes
	exit_code:     int,
}

Execute_Options :: struct {
	req:           runhost.Request,
	name, id:      string,
	has_local_max: bool,
	local_values:  dr.Run_Options,
}

// The tail is the --launch tail with the identity operands after the run ID.
execute_serve_parse :: proc(tail: []string) -> (opts: Execute_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--execute-workflow" && tail[1] == "--help" { return {}, true, true }
	if len(tail) < 10 || tail[0] != "--execute-workflow" || tail[2] != "--workflow-name" || tail[4] != "--workflow-id" {
		return {}, false, false
	}
	if !tr.name_valid(tail[3]) || !tr.name_valid(tail[5]) { return {}, false, false }
	launch: [40]string
	values: [2 * dr.MAX_BINDINGS + 28]string
	// A durable argv prefix supplies only the route context for the shared parser.
	values[0], values[1], values[2], values[3], values[4] = "workflow.json", "--store", tail[7], "--run-id", tail[1]
	n, v, has_max, split := execute_value_operands(tail, launch[:], values[5:])
	if !split {return {}, false, false}
	req, launch_help, launch_ok := launch_serve_parse(launch[:n])
	if !launch_ok || launch_help { return {}, false, false }
	opts = {req = req, name = tail[3], id = tail[5], has_local_max = has_max}
	if v != 0 {
		parsed, refused := dr.parse_run(values[:5 + v])
		if refused.code != .None {return {}, false, false}
		if has_max && parsed.values[.Disable_Default_Loop_Guard] == "true" {return {}, false, false}
		if has_max {parsed.max_steps = req.max_steps}
		opts.local_values = parsed
	}
	return opts, false, true
}

execute_schema_init :: proc(s: ^Execute_Schema, resolve: gql.Resolve_Proc) {
	s^ = {}
	s.input_fields = {
		{name = "workflowName", type = gql.ty_nn("String")},
		{name = "topic", type = gql.ty("String")},
		{name = "runtimeVariables", type = gql.ty("JSONObject")},
		{name = "instanceIdentity", type = gql.ty("String")},
		{name = "nodePatch", type = gql.ty("JSONObject")},
		{name = "maxSteps", type = gql.ty("Int")},
		{name = "maxConcurrency", type = gql.ty("Int")},
		{name = "maxLoopIterations", type = gql.ty("Int")},
		{name = "disableDefaultLoopGuard", type = gql.ty("Boolean")},
		{name = "defaultTimeoutMs", type = gql.ty("Int")},
		{name = "botId", type = gql.ty("String")},
		{name = "stallRecovery", type = gql.ty("StallRecoveryInput")},
	}
	s.stall_fields = {
		{name = "enabled", type = gql.ty("Boolean")},
		{name = "checkIntervalSeconds", type = gql.ty("Int")},
		{name = "stallThresholdSeconds", type = gql.ty("Int")},
		{name = "nudgeGraceSeconds", type = gql.ty("Int")},
		{name = "strategy", type = gql.ty("StallStrategyInput")},
		{name = "nudgePrompt", type = gql.ty("String")},
		{name = "maxNudges", type = gql.ty("Int")},
		{name = "maxHandoverRestarts", type = gql.ty("Int")},
		{name = "handoverPromptTemplate", type = gql.ty("String")},
	}
	s.option_fields = {{name = "entryStep", type = gql.ty("String")}}
	s.strategies = {"NUDGE", "RERUN"}
	s.payload_fields = {
		{name = "workflowExecutionId", type = gql.ty_nn("String")},
		{name = "sessionId", type = gql.ty_nn("String")},
		{name = "status", type = gql.ty_nn("String")},
		{name = "exitCode", type = gql.ty_nn("Int")},
	}
	s.types = {
		{name = "ExecuteWorkflowInput", kind = .Input_Object, inputs = s.input_fields[:]},
		{name = "StallRecoveryInput", kind = .Input_Object, inputs = s.stall_fields[:]},
		{name = "StallStrategyInput", kind = .Enum, values = s.strategies[:]},
		{name = "ExecuteWorkflowOptionsInput", kind = .Input_Object, inputs = s.option_fields[:]},
		{name = "ExecuteWorkflowPayload", kind = .Object, fields = s.payload_fields[:]},
		{name = "JSONObject", kind = .JSON_Object},
	}
	s.args = {
		{name = "input", type = gql.ty_nn("ExecuteWorkflowInput")},
		{name = "options", type = gql.ty("ExecuteWorkflowOptionsInput")},
	}
	s.queries = {{name = EXECUTE_SENTINEL, result = gql.ty("Boolean"), resolve = resolve}}
	s.mutations = {{name = EXECUTE_FIELD, args = s.args[:], result = gql.ty_nn("ExecuteWorkflowPayload"), resolve = resolve}}
	s.schema = {types = s.types[:], queries = s.queries[:], mutations = s.mutations[:]}
}

// Initialise a host in place. req borrows argv.
execute_host_init :: proc(host: ^Execute_Host, opts: Execute_Options, start: time.Tick) {
	host.server.req = opts.req
	host.server.start = start
	host.name, host.has_local_max = opts.name, opts.has_local_max
	lg.lg_init(&host.server.gate)
	rs.rs_init(&host.server.session)
	execute_schema_init(&host.schema, execute_probe_resolve)
}

@(private = "file")
execute_authorize :: proc(ctx, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	host := cast(^Execute_Host)ctx
	if host == nil { return .Deny }
	server := &host.serve.server
	if principal == nil || principal != launch_principal(server) || kind != .Mutation || field != EXECUTE_FIELD {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	if !rs.rs_check(&server.session, true) || !lg.lg_admit(&server.gate, true) { return .Deny }
	return .Allow
}

execute_mount_ok :: proc(ctx: rawptr) -> bool {
	host := cast(^Execute_Host)ctx
	_, err := gql.mount(host.schema.schema, execute_authorize, ctx, launch_limits())
	return err == .None
}

// Shape and member count only. The value itself never leaves the callback.
@(private = "file")
execute_object :: proc(input: gql.Value, name: string) -> tr.Object_Field {
	v, has := typed_present(input, name)
	if !has { return {} }
	return {present = true, is_object = v.kind == .Object, members = len(v.fields)}
}

// Measure what the request asserted. Only scalar facts outlive the request arena.
@(private = "file")
execute_facts :: proc(host: ^Execute_Host, args: gql.Value) -> (f: tr.Execute_Facts, ok: bool) {
	input := typed_present(args, "input") or_return
	name := typed_present(input, "workflowName") or_return
	f.name_equal = name.s == host.name
	if bot, has := typed_present(input, "botId"); has {
		if len(strings.trim_space(bot.s)) == 0 { f.bot_blank = true } else { f.unbound = true }
	}
	f.runtime_variables = execute_object(input, "runtimeVariables")
	f.node_patch = execute_object(input, "nodePatch")
	for field in ([?]string{"topic", "instanceIdentity", "stallRecovery"}) {
		if _, has := typed_present(input, field); has { f.unbound = true }
	}
	if host.server.intent.bound_values == nil {
		if _, has := typed_present(input, "disableDefaultLoopGuard"); has { f.unbound = true }
		for field in ([?]string{"maxConcurrency", "maxLoopIterations", "defaultTimeoutMs"}) {
			if v, has := typed_present(input, field); has {
				if v.i <= 0 { f.bad_budget = true } else { f.unbound = true }
			}
		}
	}
	if v, has := typed_present(input, "maxSteps"); has {
		f.has_max_steps, f.has_local_max = true, host.has_local_max
		f.bad_budget = f.bad_budget || v.i <= 0
		f.max_equal = v.i == i64(host.server.req.max_steps)
	}
	if options, has := typed_present(args, "options"); has {
		if entry, has_entry := typed_present(options, "entryStep"); has_entry {
			intent := &host.server.intent
			f.has_entry = true
			f.entry_equal = intent.entry_len > 0 && entry.s == string(intent.entry[:intent.entry_len])
		}
	}
	return f, true
}

@(private = "file")
execute_probe_resolve :: proc(ctx, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	host := cast(^Execute_Host)ctx
	if host == nil || principal == nil || principal != launch_principal(&host.serve.server) || kind != .Mutation ||
	   field != EXECUTE_FIELD || host.probe_calls != 0 {
		return {}, .Failed
	}
	facts, facts_ok := execute_facts(host, args)
	id, id_ok := runtime_decimal(host.server.req.run_id, arena)
	if !facts_ok || !id_ok { return {}, .Failed }
	value, built := typed_object(arena,
		{name = "workflowExecutionId", value = gql.v_str(id)},
		{name = "sessionId", value = gql.v_str(id)},
		{name = "status", value = gql.v_str(host.status)},
		{name = "exitCode", value = gql.v_int(i64(host.exit_code))},
	)
	if !built { return {}, .Failed }
	host.facts = facts
	if frozen := host.server.intent.bound_values; frozen != nil {
		measurement, ok := measure_execute_values(args, facts, runhost.effective_options(frozen), arena)
		if !ok {return {}, .Failed}
		host.measurements[host.probe_pass] = measurement
	}
	host.probe_calls += 1
	return value, .None
}

// Production owner call.
execute_run_native :: proc(ctx: rawptr, intent: ^runhost.Launch_Intent, gate: ^lg.Gate, live: runhost.Launch_Live_Proc, live_ctx: rawptr) -> runhost.Launch_Report {
	return runhost.launch_execute(intent, gate, live, live_ctx, context.allocator)
}

// Probe, decide, reserve every reply, then launch once. run is injected so that
// tests can count the owner entry.
execute_dispatch :: proc(
	host: ^Execute_Host, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator,
	run: Execute_Run_Proc, run_ctx: rawptr,
) -> (gql.Response, gql.Exec_Error) {
	if host == nil || principal == nil || principal != launch_principal(&host.serve.server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	server := &host.serve.server
	lim := limits
	lim.root_fields = tr.root_limit(lim.root_fields)
	mounted, err := gql.mount(host.schema.schema, execute_authorize, rawptr(host), lim)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	latch: Typed_Latch
	reserve := typed_latch(&latch, allocator)
	// completed, cancelled, RESOLVER, INTERNAL
	replies: [4]gql.Response
	defer typed_release(replies[:], allocator)
	host.probe_pass = 0
	host.status, host.exit_code, _ = tr.execute_status(.Succeeded)
	replies[0] = typed_probe(&mounted, principal, body, lim, reserve, &host.probe_calls)
	if replies[0].outcome != .Data { return typed_take(&replies[0]), .None }
	if !tr.probed_once(host.probe_calls) { return gql.error_response(.Validation, allocator = allocator), .None }
	first_facts, first := host.facts, host.measurements[0]
	enabled := server.intent.bound_values != nil
	refusal := tr.decide_effective_execute(first) if enabled else tr.decide_execute(first_facts)
	if refusal != .None { return typed_refusal(refusal, allocator), .None }
	host.probe_pass = 1
	host.status, host.exit_code, _ = tr.execute_status(.Cancelled)
	replies[1] = typed_probe(&mounted, principal, body, lim, reserve, &host.probe_calls)
	if !typed_probe_ok(replies[1], host.probe_calls) { return gql.error_response(.Resource_Limit, allocator = allocator), .None }
	if enabled && (host.measurements[1] != first || host.facts != first_facts) {
		return gql.error_response(.Resolver, allocator = allocator), .None
	}
	replies[2] = gql.error_response(.Resolver, allocator = reserve)
	replies[3] = gql.error_response(.Internal, allocator = reserve)
	if latch.failed || replies[2].body == nil || replies[3].body == nil || !launch_live(rawptr(server)) || !rs.rs_dispatch(&server.session) {
		return gql.error_response(.Internal, allocator = allocator), .None
	}
	server.entries += 1
	server.launches += 1
	report := run(run_ctx, &server.intent, &server.gate, launch_live, rawptr(server))
	chosen := 2
	if report.ok {
		status, _, answered := tr.execute_status(tr.terminal_of(report.cause))
		bound := server.intent.identified && runhost.identity_matches(server.intent.req.root, report.session_id, &server.intent.identity)
		if !tr.publishable(report.session_id == server.req.run_id, bound, true) {
			chosen = 3
		} else if answered && report.terminal && !report.waiting {
			chosen = 0 if status == "completed" else 1
		}
	}
	if !rs.rs_settle(&server.session, chosen < 2) { chosen = 3 }
	return typed_take(&replies[chosen]), .None
}

@(private = "file")
execute_server_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	return execute_dispatch(cast(^Execute_Host)ctx, principal, body, limits, allocator, execute_run_native, nil)
}

// Entry for argv after `workflow serve` when it begins with --execute-workflow.
execute_serve_main :: proc(tail: []string) -> int {
	opts, help, ok := execute_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, EXECUTE_SERVE_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, EXECUTE_SERVE_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals_cooperative() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	code := execute_serve_run(opts, start)
	catalog_serve_signals_restore()
	if sig := catalog_serve_stopped(); sig != 0 { return 128 + int(sig) }
	return code
}

@(private = "file")
execute_serve_run :: proc(opts: Execute_Options, start: time.Tick) -> int {
	host, herr := new(Execute_Host)
	if herr != nil { return catalog_serve_fail("operands", 1) }
	defer {
		mem.zero_explicit(host, size_of(Execute_Host))
		free(host)
	}
	execute_host_init(host, opts, start)
	defer {
		launch_serve_close(&host.serve)
		host.schema = {}
	}
	intent: runhost.Launch_Intent
	code: string
	frozen: runhost.Effective_Launch
	defer runhost.effective_release(&frozen)
	if opts.local_values.present & dr.EFFECTIVE_OPTIONS != {} {
		local := opts.local_values
		variables, patches: lv.Document
		defer lv.release(&variables)
		defer lv.release(&patches)
		options, exit := load_launch_options(&local, opts.req, &variables, &patches, context.allocator)
		if exit != 0 {return exit}
		intent, code = runhost.launch_prepare_effective(opts.req, options, &frozen, true, context.allocator)
	} else {
		intent, code = runhost.launch_prepare(opts.req, context.allocator)
	}
	if len(code) != 0 || !runhost.launch_identify(&intent, opts.name, opts.id) {
		_ = lg.lg_prepare(&host.server.gate, false)
		return catalog_serve_fail("operands", 1)
	}
	host.server.intent = intent
	if !lg.lg_prepare(&host.server.gate, true) { return catalog_serve_fail("operands", 1) }
	host.session = &host.server.session
	host.principal = launch_principal(&host.server)
	host.announced, host.announced_ctx = launch_serve_announced, rawptr(&host.serve)
	return oneshot_run(
		&host.shot, &host.server.session, execute_mount_ok, rawptr(host),
		execute_server_proc, rawptr(host), launch_serve_identify, rawptr(&host.serve),
		launch_limits(), start,
	)
}
