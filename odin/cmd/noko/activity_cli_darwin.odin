#+build darwin
package main

// Session activity commands:
//
//   noko session health N --store ROOT [--output json|text]
//   noko graphql|gql session-health N --store ROOT [--output json|text]
//   noko graphql|gql session-progress N --store ROOT [--output json|text]
//   noko workflow serve --session-activity N --store ROOT --once --allow health|progress
//
// Direct health calls the shared typed read once. A GraphQL helper runs one
// fixed query through the mounted executor under one command grant and opens
// no socket. Invalid operands exit 2 before any IO. The trusted local operator
// sees one fixed category line on failure and never raw input or store detail.

import "core:mem"
import "core:strings"
import "core:time"
import flowrun "../../flowrun"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import rs "../../runtimesession"
import sv "../../sessionview"
import gql "../../../vendor/odin-graphql/graphql"

SESSION_HEALTH_USAGE :: "usage: noko session health N --store ROOT [--output json|text]\n"
GRAPHQL_HEALTH_USAGE :: "usage: noko graphql|gql session-health N --store ROOT [--output json|text]\n"
GRAPHQL_PROGRESS_USAGE :: "usage: noko graphql|gql session-progress N --store ROOT [--output json|text]\n"
ACTIVITY_SERVE_USAGE :: "usage: noko workflow serve --session-activity N --store ROOT --once --allow health|progress\n"

ACTIVITY_HEALTH_QUERY :: "query($id: String!) { sessionHealth(sessionId: $id) }"
ACTIVITY_PROGRESS_QUERY :: "{ sessionProgress { code view { sessionId revision terminal status engine { engineRevision attempts receipts allowanceUsed allowanceLeft } latestBackendEventAgeMs parentSessionId workflowId previousStatus failureKind currentStep currentStage newExecutionCount effectiveStepBudget gateVisitCounts activeBackend createdAt updatedAt } } }"

Activity_Options :: struct {
	run_id: u64,
	root:   string, // borrowed from argv
	text:   bool,
}

// Exact positional grammar: `N --store ROOT [--output json|text]`, or one
// `--help` or `-h`.
activity_parse :: proc(tail: []string) -> (opts: Activity_Options, help: bool, ok: bool) {
	if len(tail) == 1 && (tail[0] == "--help" || tail[0] == "-h") { return {}, true, true }
	if (len(tail) != 3 && len(tail) != 5) || tail[1] != "--store" { return }
	id, id_ok := runhost.canonical_run_id(tail[0])
	if !id_ok || !runhost.root_spelling_ok(tail[2]) { return }
	text := false
	if len(tail) == 5 {
		if tail[3] != "--output" || (tail[4] != "json" && tail[4] != "text") { return }
		text = tail[4] == "text"
	}
	return {run_id = id, root = tail[2], text = text}, false, true
}

Activity_Serve_Options :: struct {
	run_id: u64,
	root:   string,
	grant:  sv.Activity_Grant,
}

activity_serve_parse :: proc(tail: []string) -> (opts: Activity_Serve_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--session-activity" && tail[1] == "--help" { return {}, true, true }
	if len(tail) != 7 || tail[0] != "--session-activity" || tail[2] != "--store" || tail[4] != "--once" || tail[5] != "--allow" { return }
	id, id_ok := runhost.canonical_run_id(tail[1])
	grant := sv.activity_grant_of(tail[6])
	if !id_ok || !runhost.root_spelling_ok(tail[3]) || grant == .None { return }
	return {run_id = id, root = tail[3], grant = grant}, false, true
}

// The fixed stderr category of a refused read.
activity_category :: proc(report: runhost.Activity_Report) -> (head, detail: string) {
	if report.absent { return "SESSION_NOT_FOUND", "" }
	return "SESSION_STORE_ERROR", sv.code_name(report.code)
}

@(private = "file")
activity_fail :: proc(head: string, detail := "") -> int {
	_ = pdfcli.write_all(.Err, head)
	if detail != "" {
		_ = pdfcli.write_all(.Err, " ")
		_ = pdfcli.write_all(.Err, detail)
	}
	_ = pdfcli.write_all(.Err, "\n")
	return 1
}

// Projected values hold only objects, nulls, non-negative integers, decimal
// strings and static names. Anything that would need escaping is refused.
@(private = "file")
activity_plain :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] < 0x20 || s[i] > 0x7e || s[i] == '"' || s[i] == '\\' { return false }
	}
	return true
}

activity_json :: proc(b: ^strings.Builder, v: gql.Value) -> bool {
	#partial switch v.kind {
	case .Null: strings.write_string(b, "null")
	case .Int: strings.write_i64(b, v.i)
	case .String:
		if !activity_plain(v.s) { return false }
		strings.write_byte(b, '"')
		strings.write_string(b, v.s)
		strings.write_byte(b, '"')
	case .Object:
		strings.write_byte(b, '{')
		for f, i in v.fields {
			if i > 0 { strings.write_byte(b, ',') }
			strings.write_byte(b, '"')
			strings.write_string(b, f.name)
			strings.write_string(b, `":`)
			if !activity_json(b, f.value) { return false }
		}
		strings.write_byte(b, '}')
	case:
		return false
	}
	return true
}

// One `key: value` line per scalar. Nested keys are joined with a dot.
activity_lines :: proc(b: ^strings.Builder, v: gql.Value, prefix: string, arena: mem.Allocator) -> bool {
	if v.kind != .Object { return false }
	for f in v.fields {
		key := f.name
		if prefix != "" {
			joined, err := strings.concatenate({prefix, ".", f.name}, arena)
			if err != nil { return false }
			key = joined
		}
		#partial switch f.value.kind {
		case .Object:
			if !activity_lines(b, f.value, key, arena) { return false }
		case .Null, .Int, .String:
			strings.write_string(b, key)
			strings.write_string(b, ": ")
			if f.value.kind == .Null {
				strings.write_string(b, "null")
			} else if f.value.kind == .Int {
				strings.write_i64(b, f.value.i)
			} else {
				if !activity_plain(f.value.s) { return false }
				strings.write_string(b, f.value.s)
			}
			strings.write_byte(b, '\n')
		case:
			return false
		}
	}
	return true
}

// Render one projected value and write it in one piece.
@(private = "file")
activity_emit :: proc(value: gql.Value, text: bool, arena: mem.Allocator) -> int {
	b := strings.builder_make(arena)
	ok: bool
	if text {
		ok = activity_lines(&b, value, "", arena)
	} else {
		ok = activity_json(&b, value)
		strings.write_byte(&b, '\n')
	}
	if !ok { return activity_fail("INTERNAL") }
	return 0 if pdfcli.write_all(.Out, strings.to_string(b)) else 1
}

// Entry for argv after `session health`.
session_health_main :: proc(tail: []string) -> int {
	flowrun.native_ignore_sigpipe()
	opts, help, ok := activity_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, "INVALID_SESSION_ID\n")
		_ = pdfcli.write_all(.Err, SESSION_HEALTH_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, SESSION_HEALTH_USAGE) else 1 }
	report := runhost.session_activity_read(opts.root, opts.run_id)
	if report.code != .Ok {
		head, detail := activity_category(report)
		return activity_fail(head, detail)
	}
	buf: [16384]u8
	arena: mem.Arena
	mem.arena_init(&arena, buf[:])
	a := mem.arena_allocator(&arena)
	value, projected := activity_project_health(report, a)
	if !projected { return activity_fail("INTERNAL") }
	return activity_emit(value, opts.text, a)
}

// The complete field value inside a successful response of the fixed query.
activity_field_value :: proc(grant: sv.Activity_Grant, body: string) -> (string, bool) {
	prefix, suffix := `{"data":{"sessionHealth":`, "}}"
	if grant == .Progress { prefix, suffix = `{"data":{"sessionProgress":{"code":"OK","view":`, "}}}" }
	if len(body) <= len(prefix) + len(suffix) || !strings.has_prefix(body, prefix) || !strings.has_suffix(body, suffix) {
		return "", false
	}
	return body[len(prefix):len(body) - len(suffix)], true
}

// Entry for argv after `graphql` or `gql`, beginning with the helper verb.
graphql_session_report_main :: proc(tail: []string) -> int {
	flowrun.native_ignore_sigpipe()
	if len(tail) == 0 { return 2 }
	grant := sv.Activity_Grant.Progress
	usage := GRAPHQL_PROGRESS_USAGE
	if tail[0] == "session-health" {
		grant, usage = .Health, GRAPHQL_HEALTH_USAGE
	}
	opts, help, ok := activity_parse(tail[1:])
	if !ok {
		_ = pdfcli.write_all(.Err, "INVALID_SESSION_ID\n")
		_ = pdfcli.write_all(.Err, usage)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, usage) else 1 }

	server: Activity_Server
	defer mem.zero_explicit(&server, size_of(server))
	if !activity_server_init(&server, opts.root, opts.run_id, grant, activity_read_confirmed, nil) {
		return activity_fail("INTERNAL")
	}
	// The same wrapper steps as one loopback attempt, without a listener.
	shot: Oneshot
	defer oneshot_close(&shot, &server.session)
	if !rs.rs_prepare(&server.session, activity_server_mount_ok(&server)) || !rs.rs_bind(&server.session, true) ||
	   !rs.rs_begin(&server.session) || !rs.rs_identify(&server.session, true) {
		return activity_fail("INTERNAL")
	}
	// The run id is canonical decimal, so it needs no JSON escaping.
	body := strings.builder_make()
	defer strings.builder_destroy(&body)
	strings.write_string(&body, `{"query":"`)
	strings.write_string(&body, ACTIVITY_HEALTH_QUERY if grant == .Health else ACTIVITY_PROGRESS_QUERY)
	strings.write_byte(&body, '"')
	if grant == .Health {
		strings.write_string(&body, `,"variables":{"id":"`)
		strings.write_u64(&body, opts.run_id)
		strings.write_string(&body, `"}`)
	}
	strings.write_byte(&body, '}')
	response, err := activity_server_execute_proc(
		rawptr(&server), activity_principal(&server), transmute([]u8)strings.to_string(body), runtime_limits(), context.allocator,
	)
	if err != .None { return activity_fail("INTERNAL") }
	defer gql.destroy_response(&response, context.allocator)
	_ = rs.rs_finish(&server.session, true)
	if server.reads == 1 && server.report.code != .Ok {
		head, detail := activity_category(server.report)
		return activity_fail(head, detail)
	}
	if response.outcome != .Data { return activity_fail(gql.error_code_name(response.code)) }
	value, found := activity_field_value(grant, string(response.body))
	if !found { return activity_fail("INTERNAL") }
	if !opts.text {
		line := strings.concatenate({value, "\n"})
		defer delete(line)
		return 0 if pdfcli.write_all(.Out, line) else 1
	}
	buf: [16384]u8
	arena: mem.Arena
	mem.arena_init(&arena, buf[:])
	a := mem.arena_allocator(&arena)
	projected: gql.Value
	complete: bool
	if grant == .Health {
		projected, complete = activity_project_health(server.report, a)
	} else {
		projected, complete = activity_project_progress(server.report, a)
	}
	if !complete { return activity_fail("INTERNAL") }
	return activity_emit(projected, true, a)
}

// Entry for argv after `workflow serve` when it begins with --session-activity.
activity_serve_main :: proc(tail: []string) -> int {
	opts, help, ok := activity_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, ACTIVITY_SERVE_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, ACTIVITY_SERVE_USAGE) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()

	server: Activity_Server
	shot: Oneshot
	defer mem.zero_explicit(&server, size_of(server))
	defer mem.zero_explicit(&shot, size_of(shot))
	if !activity_server_init(&server, opts.root, opts.run_id, opts.grant, activity_read_confirmed, nil) {
		return catalog_serve_fail("operands", 1)
	}
	defer oneshot_close(&shot, &server.session)
	shot.session = &server.session
	shot.principal = activity_principal(&server)
	return oneshot_run(
		&shot, &server.session, activity_mount_proc, rawptr(&server),
		activity_server_execute_proc, rawptr(&server), oneshot_identify, rawptr(&shot),
		runtime_limits(), start,
	)
}

@(private = "file")
activity_mount_proc :: proc(ctx: rawptr) -> bool {
	return activity_server_mount_ok(cast(^Activity_Server)ctx)
}
