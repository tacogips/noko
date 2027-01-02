#+build darwin
package main

// `noko (graphql|gql) (session|inspect-session|workflow-session) N --store
// ROOT [--output json|jsonl|text]`. The actions run the same mounted query as
// the loopback host, in process, with a fresh local principal and a fixed
// document. No listener, shell, discovery or agent.

import "core:mem"
import flowrun "../../flowrun"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import rs "../../runtimesession"
import ss "../../sessionsnapshot"
import gql "../../../vendor/odin-graphql/graphql"

SNAPSHOT_CLI_USAGE :: "usage: noko graphql|gql session|inspect-session|workflow-session N --store ROOT [--output json|jsonl|text]\n"
SNAPSHOT_CLI_HELP :: `usage: noko graphql|gql session|inspect-session|workflow-session N --store ROOT [--output json|jsonl|text]
Read one saved run through the workflowSession GraphQL query. N is the run id
(a canonical positive decimal) and ROOT an absolute private store. The output
object has parentSessionId, rootSessionId, sessionId and status. status is
completed, cancelled, failed or null for a confirmed nonterminal run. json and
jsonl print one compact line and are the default. text prints one line per key.
Exit 0 is success, 2 is usage and 1 is SESSION_NOT_FOUND, SESSION_STORE_ERROR or
an unavailable snapshot. Nothing launches, resumes, repairs or writes a run.
`

SNAPSHOT_UNAVAILABLE :: "snapshot unavailable\n"
SNAPSHOT_NOT_FOUND_ENVELOPE :: "{\"data\":null,\"errors\":[{\"message\":\"workflowSession failed\",\"extensions\":{\"code\":\"SESSION_NOT_FOUND\"}}]}\n"
SNAPSHOT_STORE_ENVELOPE :: "{\"data\":null,\"errors\":[{\"message\":\"workflowSession failed\",\"extensions\":{\"code\":\"SESSION_STORE_ERROR\"}}]}\n"
SNAPSHOT_OUTPUT_BYTES :: 512

Snapshot_Cli_Options :: struct {
	id_text: string, // borrowed from argv
	root:    string, // borrowed from argv
	text:    bool,
}

// One positional ID, one --store and at most one --output, in any order.
snapshot_cli_parse :: proc(tail: []string) -> (opts: Snapshot_Cli_Options, help: bool, ok: bool) {
	if len(tail) == 1 && (tail[0] == "--help" || tail[0] == "-h") { return {}, true, true }
	if len(tail) != 3 && len(tail) != 5 { return }
	have_id, have_store, have_output := false, false, false
	for i := 0; i < len(tail); i += 1 {
		switch tail[i] {
		case "--store":
			if have_store || i + 1 >= len(tail) || !runhost.root_spelling_ok(tail[i + 1]) { return {}, false, false }
			have_store, opts.root = true, tail[i + 1]
			i += 1
		case "--output":
			if have_output || i + 1 >= len(tail) { return {}, false, false }
			switch tail[i + 1] {
			case "json", "jsonl":
			case "text": opts.text = true
			case: return {}, false, false
			}
			have_output = true
			i += 1
		case:
			_, id_ok := runhost.canonical_run_id(tail[i])
			if have_id || !id_ok || tail[i] == "0" { return {}, false, false }
			have_id, opts.id_text = true, tail[i]
		}
	}
	if !have_id || !have_store { return {}, false, false }
	return opts, false, true
}

Snapshot_Cli_Result :: struct {
	code:      int,
	to_stderr: bool,
	n:         int, // bytes written into the caller's buffer
}

@(private = "file")
snapshot_cli_emit :: proc(out: []u8, code: int, to_stderr: bool, text: string) -> Snapshot_Cli_Result {
	return {code = code, to_stderr = to_stderr, n = copy(out, text)}
}

// The fixed document. N is canonical decimal, so it needs no escaping.
snapshot_cli_body :: proc(buf: []u8, id_text: string) -> (string, bool) {
	head := `{"query":"query($id: String!) { workflowSession(sessionId: $id) }","variables":{"id":"`
	tail := `"}}`
	if len(head) + len(id_text) + len(tail) > len(buf) { return "", false }
	n := copy(buf, head)
	n += copy(buf[n:], id_text)
	n += copy(buf[n:], tail)
	return string(buf[:n]), true
}

// Execute one initialised server and render into out. All response memory is
// released before returning.
snapshot_cli_render :: proc(server: ^Snapshot_Server, text_mode: bool, out: []u8, allocator: mem.Allocator) -> Snapshot_Cli_Result {
	body_buf: [192]u8
	body, body_ok := snapshot_cli_body(body_buf[:], server.id_text)
	s := &server.session
	started := body_ok && snapshot_server_mount_ok(server) && rs.rs_prepare(s, true) && rs.rs_bind(s, true) && rs.rs_begin(s) && rs.rs_identify(s, true)
	defer {
		_ = rs.rs_finish(s, true)
		_ = rs.rs_stop(s)
		for _ in 0 ..< 4 {
			if !rs.rs_release(s) { break }
		}
	}
	if !started { return snapshot_cli_emit(out, 1, true, SNAPSHOT_UNAVAILABLE) }
	response, err := snapshot_server_execute_proc(rawptr(server), snapshot_principal(server), transmute([]byte)body, runtime_limits(), allocator)
	defer gql.destroy_response(&response, allocator)
	if s.read == .Granted { _ = rs.rs_settle(s, false) }
	if err != .None { return snapshot_cli_emit(out, 1, true, SNAPSHOT_UNAVAILABLE) }
	if response.outcome != .Data {
		if response.code == .Resolver && server.observed && server.outcome != .Confirmed {
			envelope := SNAPSHOT_NOT_FOUND_ENVELOPE if server.outcome == .Missing else SNAPSHOT_STORE_ENVELOPE
			return snapshot_cli_emit(out, 1, false, envelope)
		}
		return snapshot_cli_emit(out, 1, true, SNAPSHOT_UNAVAILABLE)
	}
	prefix := `{"data":{"workflowSession":`
	suffix := `}}`
	text := string(response.body)
	if len(text) <= len(prefix) + len(suffix) || text[:len(prefix)] != prefix || text[len(text) - len(suffix):] != suffix {
		return snapshot_cli_emit(out, 1, true, SNAPSHOT_UNAVAILABLE)
	}
	object := text[len(prefix):len(text) - len(suffix)]
	if text_mode {
		n, ok := ss.render_text(object, out)
		if !ok { return snapshot_cli_emit(out, 1, true, SNAPSHOT_UNAVAILABLE) }
		return {code = 0, n = n}
	}
	if len(object) >= len(out) { return snapshot_cli_emit(out, 1, true, SNAPSHOT_UNAVAILABLE) }
	n := copy(out, object)
	n += copy(out[n:], "\n")
	return {code = 0, n = n}
}

// Entry for argv after a matched prefix and action.
snapshot_cli_main :: proc(tail: []string) -> int {
	flowrun.native_ignore_sigpipe()
	opts, help, ok := snapshot_cli_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, SNAPSHOT_CLI_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, SNAPSHOT_CLI_HELP) else 1 }
	server: Snapshot_Server
	defer mem.zero_explicit(&server, size_of(server))
	out: [SNAPSHOT_OUTPUT_BYTES]u8
	defer mem.zero_explicit(&out, size_of(out))
	if !snapshot_server_init(&server, opts.root, opts.id_text, snapshot_read_confirmed, nil) {
		_ = pdfcli.write_all(.Err, SNAPSHOT_UNAVAILABLE)
		return 1
	}
	result := snapshot_cli_render(&server, opts.text, out[:], context.allocator)
	written := false
	if result.to_stderr {
		written = pdfcli.write_all(.Err, string(out[:result.n]))
	} else {
		written = pdfcli.write_all(.Out, string(out[:result.n]))
	}
	if !written {
		_ = pdfcli.write_all(.Err, SNAPSHOT_UNAVAILABLE)
		return 1
	}
	return result.code
}
