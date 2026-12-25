#+test
#+build darwin
package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import client "../../records/client"
import records "../../records"
import flowrun "../../flowrun"

// Parse, route and reply boundaries of the records operator entry. The session
// runs against counted fakes, so no owner child, store or network is touched.
// The pipe tests use real descriptors in the isolated test process.

rc_test_bindings :: proc(shared: []string) -> [2]client.Binding {
	return {
		{workflow = "wf-a", shared = shared, allowed = {.Get, .List, .Query, .Set, .Delete, .Page}},
		{workflow = "wf-ro", allowed = {.Get, .List, .Query}},
	}
}

Rc_Fake :: struct {
	frames:     [dynamic]string,
	next:       int,
	end:        Rc_Read,
	replies:    [dynamic]string,
	write_fail: int, // 1 based index of the write that fails, zero never
	writes:     int,
	starts:     int,
	stops:      int,
	executes:   int,
	calls:      int,
	start_ok:   bool,
	stop_ok:    bool,
	// scripted answers
	output:     string,
	revision:   u64,
	status:     client.Status,
	head:       u64,
	head_st:    client.Status,
	keys:       []string,
	complete:   bool,
	reason:     records.Reason,
	// observed
	expected:   u64,
	input:      string,
	config:     string,
	workflow:   string,
	scope:      string,
}

rc_fake_make :: proc() -> Rc_Fake {
	return Rc_Fake{start_ok = true, stop_ok = true, end = .Eof, output = "{}", complete = true}
}

rc_fake_destroy :: proc(f: ^Rc_Fake) {
	for s in f.frames {
		delete(s)
	}
	for s in f.replies {
		delete(s)
	}
	delete(f.frames)
	delete(f.replies)
	delete(f.input)
	delete(f.config)
	delete(f.workflow)
	delete(f.scope)
}

rc_fake_push :: proc(f: ^Rc_Fake, frame: string) {
	append(&f.frames, strings.clone(frame))
}

rc_fake_read :: proc(data: rawptr, allocator: runtime.Allocator) -> ([]u8, Rc_Read) {
	f := (^Rc_Fake)(data)
	if f.next >= len(f.frames) {
		return nil, f.end
	}
	body := make([]u8, len(f.frames[f.next]), allocator)
	copy(body, f.frames[f.next])
	f.next += 1
	return body, .Ok
}

rc_fake_write :: proc(data: rawptr, frame: []u8) -> bool {
	f := (^Rc_Fake)(data)
	f.writes += 1
	if f.write_fail == f.writes {
		return false
	}
	n := int(frame[0]) << 24 | int(frame[1]) << 16 | int(frame[2]) << 8 | int(frame[3])
	if n != len(frame) - 4 {
		return false
	}
	append(&f.replies, strings.clone(string(frame[4:])))
	return true
}

rc_fake_start :: proc(data: rawptr) -> bool {
	f := (^Rc_Fake)(data)
	f.starts += 1
	return f.start_ok
}

rc_fake_stop :: proc(data: rawptr) -> bool {
	f := (^Rc_Fake)(data)
	f.stops += 1
	return f.stop_ok
}

rc_fake_execute :: proc(data: rawptr, slot: int, workflow, node, version, input, config: string, expected: u64, allocator: runtime.Allocator) -> (string, u64, client.Status) {
	f := (^Rc_Fake)(data)
	f.executes += 1
	f.expected = expected
	delete(f.input)
	delete(f.config)
	delete(f.workflow)
	f.input = strings.clone(input)
	f.config = strings.clone(config)
	f.workflow = strings.clone(workflow)
	if f.status != .None {
		return "", f.revision, f.status
	}
	return strings.clone(f.output, allocator), f.revision, .None
}

rc_fake_call :: proc(data: rawptr, slot: int, req: client.Request, allocator: runtime.Allocator) -> (client.Result, client.Status) {
	f := (^Rc_Fake)(data)
	f.calls += 1
	delete(f.scope)
	f.scope = strings.clone(req.scope)
	if req.op == .Head {
		return client.Result{revision = f.head}, f.head_st
	}
	res := client.Result {
		complete = f.complete,
		reason   = f.reason,
		visited  = 3,
		scanned  = 4,
		steps    = 5,
	}
	res.entries = make([]client.Entry, len(f.keys), allocator)
	for k, i in f.keys {
		res.entries[i].key = strings.clone(k, allocator)
	}
	return res, f.status
}

rc_run :: proc(f: ^Rc_Fake, b: []client.Binding) -> int {
	io := Rc_Io {
		data  = f,
		read  = rc_fake_read,
		write = rc_fake_write,
	}
	be := Rc_Backend {
		data    = f,
		start   = rc_fake_start,
		execute = rc_fake_execute,
		call    = rc_fake_call,
		stop    = rc_fake_stop,
	}
	return rc_session(io, be, b)
}

RC_REGISTER :: `{"v":1,"op":"register"}`
RC_READY :: `{"v":1,"status":"ready","clients":2}`

rc_exec :: proc(slot: int, node, input, config, tail: string) -> string {
	return strings.concatenate(
		{`{"v":1,"op":"execute","slot":`, fmt.tprintf("%d", slot), `,"node":"`, node, `","version":"1","input":`, input, `,"config":`, config, tail, `}`},
		context.temp_allocator,
	)
}

// ---- route and argv ----

@(test)
records_cli_route_is_the_exact_pair :: proc(t: ^testing.T) {
	yes := [][]string {
		{"noko", "service", "records"},
		{"noko", "service", "records", "open"},
		{"noko", "service", "records", "--help"},
	}
	no := [][]string {
		{"noko"},
		{"noko", "service"},
		{"noko", "service", "other"},
		{"noko", "records", "service"},
		{"noko", "workflow", "serve"},
		{"noko", "work", "serve"},
		{"noko", "--help"},
		{"noko", RECORDS_OWNER_MODE},
	}
	for a in yes {
		testing.expect(t, records_cli_route(a))
	}
	for a in no {
		testing.expect(t, !records_cli_route(a))
	}
}

@(test)
records_cli_args_accept_the_exact_form :: proc(t: ^testing.T) {
	args := []string{"create", "/private/x", "principal-1", "--client", "wf-a", "--allow", "get,set,delete,list,query,page", "--share", "p1", "--share", "p2", "--client", "wf-ro", "--allow", "get"}
	l, ok := rc_parse_args(args)
	defer rc_destroy_launch(&l)
	testing.expect(t, ok)
	testing.expect(t, l.create)
	testing.expect_value(t, len(l.bindings), 2)
	testing.expect_value(t, len(l.bindings[0].shared), 2)
	testing.expect_value(t, len(l.bindings[1].shared), 0)
	testing.expect_value(t, l.bindings[0].allowed, client.Permissions{.Get, .List, .Query, .Set, .Delete, .Page})
	testing.expect_value(t, l.bindings[1].allowed, client.Permissions{.Get})
	l2, ok2 := rc_parse_args({"open", "/private/x", "p", "--client", "w", "--allow", "get"})
	defer rc_destroy_launch(&l2)
	testing.expect(t, ok2 && !l2.create)
}

@(test)
records_cli_args_reject_every_malformed_form :: proc(t: ^testing.T) {
	bad := [][]string {
		{},
		{"create"},
		{"make", "/private/x", "p", "--client", "w", "--allow", "get"},
		{"Open", "/private/x", "p", "--client", "w", "--allow", "get"},
		{"open", "relative", "p", "--client", "w", "--allow", "get"},
		{"open", "/private/x/", "p", "--client", "w", "--allow", "get"},
		{"open", "/private/../x", "p", "--client", "w", "--allow", "get"},
		{"open", "/private/x", "", "--client", "w", "--allow", "get"},
		{"open", "/private/x", "-p", "--client", "w", "--allow", "get"},
		{"open", "/private/x", "p"},
		{"open", "/private/x", "p", "--client", "w"},
		{"open", "/private/x", "p", "--allow", "get", "--client", "w"},
		{"open", "/private/x", "p", "--client", "w", "--allow", ""},
		{"open", "/private/x", "p", "--client", "w", "--allow", "get,"},
		{"open", "/private/x", "p", "--client", "w", "--allow", "get,get"},
		{"open", "/private/x", "p", "--client", "w", "--allow", "GET"},
		{"open", "/private/x", "p", "--client", "w", "--allow", "read"},
		{"open", "/private/x", "p", "--client", "-w", "--allow", "get"},
		{"open", "/private/x", "p", "--client", "", "--allow", "get"},
		{"open", "/private/x", "p", "--client", "w", "--allow", "get", "--share"},
		{"open", "/private/x", "p", "--client", "w", "--allow", "get", "--share", "w"},
		{"open", "/private/x", "p", "--client", "w", "--allow", "get", "--share", "s", "--share", "s"},
		{"open", "/private/x", "p", "--client", "w", "--allow", "get", "extra"},
		{"open", "/private/x", "p", "--client", "w", "--allow", "get", "--share", "-s"},
	}
	for a in bad {
		l, ok := rc_parse_args(a)
		testing.expectf(t, !ok, "accepted %v", a)
		testing.expect(t, l.bindings == nil && l.shared == nil)
	}
	// Binding counts: 64 are fine and 65 are not.
	many := make([dynamic]string)
	defer delete(many)
	append(&many, "open", "/private/x", "p")
	for _ in 0 ..< 64 {
		append(&many, "--client", "w", "--allow", "get")
	}
	l, ok := rc_parse_args(many[:])
	defer rc_destroy_launch(&l)
	testing.expect(t, ok)
	append(&many, "--client", "w", "--allow", "get")
	_, over := rc_parse_args(many[:])
	testing.expect(t, !over)
}

// ---- request frames ----

@(test)
records_cli_requests_reject_malformed_frames :: proc(t: ^testing.T) {
	arena: runtime.Arena
	context.allocator = runtime.arena_allocator(&arena)
	defer runtime.arena_destroy(&arena)
	ok_exec := `{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{"key":"k"},"config":{}}`
	req, ok := rc_parse_request(transmute([]u8)ok_exec, 2, true, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, req.input, `{"key":"k"}`)
	testing.expect_value(t, req.config, `{}`)
	bad := []string {
		``,
		`[]`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{},"config":{}} x`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{},"config":{}`,
		`{"v":"1","op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{},"config":{}}`,
		`{"v":2,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{},"config":{}}`,
		`{"v":1.0,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{},"config":{}}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":1,"input":{},"config":{}}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"2","input":{},"config":{}}`,
		`{"v":1,"op":"execute","slot":2,"node":"noko/kv-get","version":"1","input":{},"config":{}}`,
		`{"v":1,"op":"execute","slot":-1,"node":"noko/kv-get","version":"1","input":{},"config":{}}`,
		`{"v":1,"op":"execute","slot":0.5,"node":"noko/kv-get","version":"1","input":{},"config":{}}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":[],"config":{}}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{}}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{},"config":{},"extra":1}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{},"config":{},"expected":-1}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{},"config":{},"expected":9223372036854775808}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{},"config":{},"expected":1.5}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{},"config":{},"expected":"1"}`,
		`{"v":1,"op":"execute","slot":0,"slot":1,"node":"noko/kv-get","version":"1","input":{},"config":{}}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{"a":{"b":1,"b":2}},"config":{}}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{},"config":{"a":[{"b":1,"\u0062":2}]}}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{"data":{"x":1,"x":1}},"config":{}}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","\u0069nput":{},"input":{},"config":{}}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{"a":"\ud800"},"config":{}}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{"a":"\q"},"config":{}}`,
		`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{"a":1e999},"config":{}}`,
		`{"v":1,"op":"register","slot":0}`,
		`{"v":1,"op":"register"}`,
		`{"v":1,"op":"query","slot":0}`,
		`{"v":1,"op":"query","slot":0,"pattern":""}`,
		`{"v":1,"op":"query","slot":0,"pattern":"a","scope":""}`,
		`{"v":1,"op":"query","slot":0,"pattern":"a","extra":1}`,
		`{"v":1,"op":"query","slot":9,"pattern":"a"}`,
		`{"v":1,"op":"other"}`,
	}
	for s in bad {
		_, pok := rc_parse_request(transmute([]u8)s, 2, true, context.allocator)
		testing.expectf(t, !pok, "accepted %s", s)
	}
	// Nesting past 128 containers is refused.
	deep := strings.concatenate({strings.repeat("[", 130), strings.repeat("]", 130)})
	deep_frame := strings.concatenate({`{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{"a":`, deep, `},"config":{}}`})
	_, dok := rc_parse_request(transmute([]u8)deep_frame, 2, true, context.allocator)
	testing.expect(t, !dok)
	// Registration is first and only once.
	reg := RC_REGISTER
	_, r1 := rc_parse_request(transmute([]u8)reg, 2, false, context.allocator)
	_, r2 := rc_parse_request(transmute([]u8)reg, 2, true, context.allocator)
	_, r3 := rc_parse_request(transmute([]u8)ok_exec, 2, false, context.allocator)
	testing.expect(t, r1 && !r2 && !r3)
}

@(test)
records_cli_requests_keep_the_original_spans :: proc(t: ^testing.T) {
	arena: runtime.Arena
	context.allocator = runtime.arena_allocator(&arena)
	defer runtime.arena_destroy(&arena)
	text := "{ \"v\" : 1 , \"op\":\"execute\", \"slot\":1, \"node\":\"noko/kv-set\", \"version\":\"1\",\n \"\\u0063onfig\" : { \"x\" : [ 1.50 , \"a\\u00e9\" ] } , \"input\":{\"key\":\"k\",\"value\":{\"data\":\"}{\\\"\"}}, \"expected\":9223372036854775807 }"
	req, ok := rc_parse_request(transmute([]u8)text, 2, true, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, req.slot, 1)
	testing.expect_value(t, req.config, `{ "x" : [ 1.50 , "a\u00e9" ] }`)
	testing.expect_value(t, req.input, `{"key":"k","value":{"data":"}{\""}}`)
	testing.expect(t, req.has_expected)
	testing.expect_value(t, req.expected, u64(9223372036854775807))
}

// ---- frame transport over real pipes ----

rc_pipe :: proc(t: ^testing.T) -> Rc_Fds {
	p: [2]posix.FD
	testing.expect(t, posix.pipe(&p) == .OK)
	fds := Rc_Fds {
		in_fd  = p[0],
		out_fd = p[1],
	}
	testing.expect(t, rc_stdio_ready(fds))
	return fds
}

rc_bytes :: proc(s: string) -> []u8 {
	return transmute([]u8)s
}

rc_pipe_put :: proc(fd: posix.FD, b: []u8) {
	_ = posix.write(fd, raw_data(b), uint(len(b)))
}

@(test)
records_cli_frames_read_fragmented_and_bounded :: proc(t: ^testing.T) {
	fds := rc_pipe(t)
	defer posix.close(fds.in_fd)
	body := `{"v":1,"op":"register"}`
	head := [4]u8{0, 0, 0, u8(len(body))}
	rc_pipe_put(fds.out_fd, head[:2])
	rc_pipe_put(fds.out_fd, head[2:])
	rc_pipe_put(fds.out_fd, rc_bytes(body[:5]))
	rc_pipe_put(fds.out_fd, rc_bytes(body[5:]))
	got, st := rc_fd_read(&fds, context.allocator)
	testing.expect_value(t, st, Rc_Read.Ok)
	testing.expect_value(t, string(got), body)
	delete(got)
	// One over the cap and zero are refused before any allocation.
	over := RC_MAX_REQUEST + 1
	big := [4]u8{u8(over >> 24), u8(over >> 16), u8(over >> 8), u8(over)}
	rc_pipe_put(fds.out_fd, big[:])
	_, st = rc_fd_read(&fds, context.allocator)
	testing.expect_value(t, st, Rc_Read.Invalid)
	zero := [4]u8{}
	rc_pipe_put(fds.out_fd, zero[:])
	_, st = rc_fd_read(&fds, context.allocator)
	testing.expect_value(t, st, Rc_Read.Invalid)
	// A truncated body is a failure, a close at a boundary is a clean end.
	rc_pipe_put(fds.out_fd, head[:])
	rc_pipe_put(fds.out_fd, rc_bytes(body[:4]))
	posix.close(fds.out_fd)
	_, st = rc_fd_read(&fds, context.allocator)
	testing.expect_value(t, st, Rc_Read.Failed)
	_, st = rc_fd_read(&fds, context.allocator)
	testing.expect_value(t, st, Rc_Read.Eof)
}

@(test)
records_cli_frames_write_whole_and_report_a_broken_pipe :: proc(t: ^testing.T) {
	fds := rc_pipe(t)
	flowrun.native_ignore_sigpipe()
	frame := []u8{0, 0, 0, 2, '{', '}'}
	testing.expect(t, rc_fd_write(&fds, frame))
	got := [6]u8{}
	n := posix.read(fds.in_fd, raw_data(got[:]), 6)
	testing.expect_value(t, int(n), 6)
	testing.expect_value(t, got, [6]u8{0, 0, 0, 2, '{', '}'})
	posix.close(fds.in_fd)
	testing.expect(t, !rc_fd_write(&fds, frame))
	posix.close(fds.out_fd)
}

// ---- session ----

@(test)
records_cli_session_refuses_bad_registration_without_starting :: proc(t: ^testing.T) {
	bad := []string {
		rc_exec(0, "noko/kv-get", `{"key":"k"}`, `{}`, ""),
		`{"v":2,"op":"register"}`,
		`{"v":1,"op":"register","extra":1}`,
		`{"v":1,"op":"register","":1}`,
		`{"v":1,"v":1,"op":"register"}`,
		`{"v":1,"op":"query","slot":0,"pattern":"a"}`,
		`nonsense`,
		``,
	}
	shared := []string{"p1"}
	b := rc_test_bindings(shared)
	for first in bad {
		f := rc_fake_make()
		defer rc_fake_destroy(&f)
		rc_fake_push(&f, first)
		testing.expect_value(t, rc_run(&f, b[:]), 2)
		testing.expect_value(t, f.starts, 0)
		testing.expect_value(t, f.executes + f.calls, 0)
		testing.expect_value(t, len(f.replies), 1)
		testing.expect_value(t, f.replies[0], `{"v":1,"status":"Invalid"}`)
	}
	// End of input before registration is also refused and starts nothing.
	f := rc_fake_make()
	defer rc_fake_destroy(&f)
	testing.expect_value(t, rc_run(&f, b[:]), 2)
	testing.expect_value(t, f.starts, 0)
	// A start failure answers Unavailable and still runs cleanup.
	g := rc_fake_make()
	defer rc_fake_destroy(&g)
	g.start_ok = false
	rc_fake_push(&g, RC_REGISTER)
	testing.expect_value(t, rc_run(&g, b[:]), 1)
	testing.expect_value(t, g.replies[0], `{"v":1,"status":"Unavailable"}`)
	testing.expect_value(t, g.stops, 1)
}

@(test)
records_cli_session_projects_output_and_revision_separately :: proc(t: ^testing.T) {
	shared := []string{"p1"}
	b := rc_test_bindings(shared)
	f := rc_fake_make()
	defer rc_fake_destroy(&f)
	f.output = `{"saved":true,"entry":{"revision":2,"value": 1.50}}`
	f.revision = 9223372036854775807
	rc_fake_push(&f, RC_REGISTER)
	rc_fake_push(&f, rc_exec(0, "noko/kv-set", `{ "key" : "k", "value" : [1.50,"x"] }`, `{"scope":"p1"}`, `,"expected":5`))
	testing.expect_value(t, rc_run(&f, b[:]), 0)
	testing.expect_value(t, len(f.replies), 2)
	testing.expect_value(t, f.replies[0], RC_READY)
	testing.expect_value(t, f.replies[1], `{"v":1,"status":"ok","revision":9223372036854775807,"output":{"saved":true,"entry":{"revision":2,"value": 1.50}}}`)
	testing.expect_value(t, f.executes, 1)
	testing.expect_value(t, f.calls, 0) // a positive expectation needs no head
	testing.expect_value(t, f.expected, u64(5))
	testing.expect_value(t, f.input, `{ "key" : "k", "value" : [1.50,"x"] }`)
	testing.expect_value(t, f.config, `{"scope":"p1"}`)
	testing.expect_value(t, f.workflow, "wf-a")
	testing.expect_value(t, f.stops, 1)
}

@(test)
records_cli_session_checks_an_explicit_zero_against_the_head :: proc(t: ^testing.T) {
	shared := []string{"p1"}
	b := rc_test_bindings(shared)
	f := rc_fake_make()
	defer rc_fake_destroy(&f)
	f.head = 3 // a tombstone is a positive revision too
	rc_fake_push(&f, RC_REGISTER)
	rc_fake_push(&f, rc_exec(0, "noko/kv-delete", `{"key":"k"}`, `{"scope":"p1"}`, `,"expected":0`))
	testing.expect_value(t, rc_run(&f, b[:]), 0)
	testing.expect_value(t, f.replies[1], `{"v":1,"status":"Conflict","revision":3}`)
	testing.expect_value(t, f.executes, 0)
	testing.expect_value(t, f.calls, 1)
	testing.expect_value(t, f.scope, "p1")
	// At zero the node runs with zero. A failed head read never mutates.
	g := rc_fake_make()
	defer rc_fake_destroy(&g)
	rc_fake_push(&g, RC_REGISTER)
	rc_fake_push(&g, rc_exec(0, "noko/kv-set", `{"key":"k","value":1}`, `{}`, `,"expected":0`))
	g.revision = 1
	testing.expect_value(t, rc_run(&g, b[:]), 0)
	testing.expect_value(t, g.executes, 1)
	testing.expect_value(t, g.expected, u64(0))
	testing.expect_value(t, g.scope, "wf-a")
	h := rc_fake_make()
	defer rc_fake_destroy(&h)
	h.head_st = .Timeout
	rc_fake_push(&h, RC_REGISTER)
	rc_fake_push(&h, rc_exec(0, "noko/kv-set", `{"key":"k","value":1}`, `{}`, `,"expected":0`))
	testing.expect_value(t, rc_run(&h, b[:]), 1)
	testing.expect_value(t, h.executes, 0)
	testing.expect_value(t, h.replies[1], `{"v":1,"status":"No_Reply"}`)
	testing.expect_value(t, h.stops, 1)
}

@(test)
records_cli_session_refuses_unknown_and_shadowed_fields_before_mutation :: proc(t: ^testing.T) {
	shared := []string{"p1"}
	b := rc_test_bindings(shared)
	f := rc_fake_make()
	defer rc_fake_destroy(&f)
	rc_fake_push(&f, RC_REGISTER)
	// Unknown keys in input and config, and data in config.
	rc_fake_push(&f, rc_exec(0, "noko/kv-set", `{"key":"k","value":1,"extra":1}`, `{}`, `,"expected":0`))
	rc_fake_push(&f, rc_exec(0, "noko/kv-set", `{"key":"k","value":1}`, `{"extra":1}`, `,"expected":0`))
	rc_fake_push(&f, rc_exec(0, "noko/kv-get", `{"key":"k"}`, `{"data":{}}`, ``))
	// Extraneous action fields.
	rc_fake_push(&f, rc_exec(0, "noko/page-state", `{"pageId":"a","action":"load","state":{}}`, `{}`, ``))
	rc_fake_push(&f, rc_exec(0, "noko/page-state", `{"pageId":"a","action":"load"}`, `{"expectedRevision":0}`, ``))
	rc_fake_push(&f, rc_exec(0, "noko/collection-checkpoint", `{"key":"a","action":"load","items":[]}`, `{}`, ``))
	rc_fake_push(&f, rc_exec(0, "noko/collection-checkpoint", `{"key":"a","action":"acknowledge","items":[],"cursor":1}`, `{"expectedRevision":0}`, ``))
	// Repeated expectation source.
	rc_fake_push(&f, rc_exec(0, "noko/page-state", `{"pageId":"a","action":"update","state":{},"expectedRevision":0}`, `{"expectedRevision":0}`, ``))
	// Invalid action shadowed by a valid one.
	rc_fake_push(&f, rc_exec(0, "noko/page-state", `{"pageId":"a","action":"nope"}`, `{"action":"load"}`, ``))
	testing.expect_value(t, rc_run(&f, b[:]), 0)
	testing.expect_value(t, f.executes + f.calls, 0)
	testing.expect_value(t, len(f.replies), 10)
	for i in 1 ..< len(f.replies) {
		testing.expect_value(t, f.replies[i], `{"v":1,"status":"Invalid"}`)
	}
}

@(test)
records_cli_session_refuses_before_any_mutation ::proc(t: ^testing.T) {
	shared := []string{"p1"}
	b := rc_test_bindings(shared)
	f := rc_fake_make()
	defer rc_fake_destroy(&f)
	rc_fake_push(&f, RC_REGISTER)
	// Missing permission on the read only slot.
	rc_fake_push(&f, rc_exec(1, "noko/kv-set", `{"key":"k","value":1}`, `{}`, `,"expected":1`))
	rc_fake_push(&f, rc_exec(1, "noko/page-state", `{"pageId":"a","action":"update","state":{}}`, `{"expectedRevision":0}`, ``))
	// No expectation, a repeated source and an expectation on a read.
	rc_fake_push(&f, rc_exec(0, "noko/kv-set", `{"key":"k","value":1}`, `{}`, ``))
	rc_fake_push(&f, rc_exec(0, "noko/kv-delete", `{"key":"k","expectedRevision":1}`, `{}`, `,"expected":1`))
	rc_fake_push(&f, rc_exec(0, "noko/kv-get", `{"key":"k"}`, `{}`, `,"expected":1`))
	// Forged authority, plain and escaped, in either object.
	rc_fake_push(&f, rc_exec(0, "noko/kv-get", `{"key":"k","kvRoot":"/x"}`, `{}`, ``))
	rc_fake_push(&f, rc_exec(0, "noko/kv-get", `{"key":"k"}`, `{"\u0073toreId":"x"}`, ``))
	// Scopes: ungranted, malformed and shadowed in the input.
	rc_fake_push(&f, rc_exec(0, "noko/kv-get", `{"key":"k","scope":"other"}`, `{"scope":"p1"}`, ``))
	rc_fake_push(&f, rc_exec(0, "noko/kv-get", `{"key":"k"}`, `{"scope":""}`, ``))
	rc_fake_push(&f, rc_exec(0, "noko/kv-get", `{"key":"k"}`, `{"scope":3}`, ``))
	// Unknown node, unknown action, checkpoint action on a page.
	rc_fake_push(&f, rc_exec(0, "noko/kv-merge", `{}`, `{}`, ``))
	rc_fake_push(&f, rc_exec(0, "noko/page-state", `{"pageId":"a","action":"record"}`, `{}`, ``))
	rc_fake_push(&f, rc_exec(0, "noko/collection-checkpoint", `{"key":"a","action":"nope"}`, `{}`, ``))
	want := []string {
		`{"v":1,"status":"Denied"}`,
		`{"v":1,"status":"Denied"}`,
		`{"v":1,"status":"Invalid"}`,
		`{"v":1,"status":"Invalid"}`,
		`{"v":1,"status":"Invalid"}`,
		`{"v":1,"status":"Denied"}`,
		`{"v":1,"status":"Denied"}`,
		`{"v":1,"status":"Denied"}`,
		`{"v":1,"status":"Bad_Scope"}`,
		`{"v":1,"status":"Invalid"}`,
		`{"v":1,"status":"Invalid"}`,
		`{"v":1,"status":"Invalid"}`,
		`{"v":1,"status":"Invalid"}`,
	}
	testing.expect_value(t, rc_run(&f, b[:]), 0)
	testing.expect_value(t, f.executes + f.calls, 0)
	testing.expect_value(t, len(f.replies), 1 + len(want))
	for w, i in want {
		testing.expect_value(t, f.replies[i + 1], w)
	}
}

@(test)
records_cli_session_tells_conflict_from_a_lost_reply :: proc(t: ^testing.T) {
	shared := []string{"p1"}
	b := rc_test_bindings(shared)
	// A conflict is a definite answer. The session goes on.
	f := rc_fake_make()
	defer rc_fake_destroy(&f)
	f.status, f.revision = .Conflict, 7
	rc_fake_push(&f, RC_REGISTER)
	rc_fake_push(&f, rc_exec(0, "noko/kv-set", `{"key":"k","value":1}`, `{}`, `,"expected":2`))
	rc_fake_push(&f, rc_exec(0, "noko/kv-set", `{"key":"k","value":1}`, `{}`, `,"expected":7`))
	testing.expect_value(t, rc_run(&f, b[:]), 0)
	testing.expect_value(t, f.executes, 2)
	testing.expect_value(t, f.replies[1], `{"v":1,"status":"Conflict","revision":7}`)
	// A lost mutation reply is uncertain, a lost read has no reply. Both end.
	lost := []client.Status{.Timeout, .Broken, .Protocol, .Closed, .Unknown_Outcome}
	for st in lost {
		g := rc_fake_make()
		defer rc_fake_destroy(&g)
		g.status = st
		rc_fake_push(&g, RC_REGISTER)
		rc_fake_push(&g, rc_exec(0, "noko/kv-delete", `{"key":"k"}`, `{}`, `,"expected":1`))
		rc_fake_push(&g, rc_exec(0, "noko/kv-get", `{"key":"k"}`, `{}`, ``))
		testing.expect_value(t, rc_run(&g, b[:]), 1)
		testing.expect_value(t, g.replies[1], `{"v":1,"status":"Unknown_Outcome"}`)
		testing.expect_value(t, g.executes, 1)
		testing.expect_value(t, g.stops, 1)
		h := rc_fake_make()
		defer rc_fake_destroy(&h)
		h.status = st
		rc_fake_push(&h, RC_REGISTER)
		rc_fake_push(&h, rc_exec(0, "noko/page-state", `{"pageId":"a","action":"load"}`, `{}`, ``))
		testing.expect_value(t, rc_run(&h, b[:]), 1)
		testing.expect_value(t, h.replies[1], `{"v":1,"status":"No_Reply"}`)
	}
	// A definite owner status keeps its spelling and the session.
	d := rc_fake_make()
	defer rc_fake_destroy(&d)
	d.status = .Bad_Key
	rc_fake_push(&d, RC_REGISTER)
	rc_fake_push(&d, rc_exec(0, "noko/kv-get", `{"key":"k"}`, `{}`, ``))
	testing.expect_value(t, rc_run(&d, b[:]), 0)
	testing.expect_value(t, d.replies[1], `{"v":1,"status":"Bad_Key"}`)
}

@(test)
records_cli_session_replies_to_queries_without_truncating :: proc(t: ^testing.T) {
	shared := []string{"p1"}
	b := rc_test_bindings(shared)
	f := rc_fake_make()
	defer rc_fake_destroy(&f)
	f.keys = {"a\"b", "c\\d\n", "plain"}
	rc_fake_push(&f, RC_REGISTER)
	rc_fake_push(&f, `{"v":1,"op":"query","slot":0,"pattern":"*"}`)
	f.reason, f.complete = .None, true
	testing.expect_value(t, rc_run(&f, b[:]), 0)
	testing.expect_value(t, f.replies[1], `{"v":1,"status":"ok","keys":["a\"b","c\\d\u000a","plain"],"complete":true,"reason":"None","visited":3,"scanned":4,"steps":5}`)
	g := rc_fake_make()
	defer rc_fake_destroy(&g)
	g.keys = {"x"}
	g.reason, g.complete = .Bytes, false
	rc_fake_push(&g, RC_REGISTER)
	rc_fake_push(&g, `{"v":1,"op":"query","slot":1,"pattern":"*","scope":"wf-ro"}`)
	rc_fake_push(&g, `{"v":1,"op":"query","slot":1,"pattern":"*","scope":"p1"}`)
	testing.expect_value(t, rc_run(&g, b[:]), 0)
	testing.expect_value(t, g.replies[1], `{"v":1,"status":"incomplete","keys":["x"],"complete":false,"reason":"Bytes","visited":3,"scanned":4,"steps":5}`)
	testing.expect_value(t, g.replies[2], `{"v":1,"status":"Denied"}`)
	testing.expect_value(t, g.calls, 1)
	// A reply that contradicts itself is a broken channel, never a miss.
	h := rc_fake_make()
	defer rc_fake_destroy(&h)
	h.reason, h.complete = .Rows, true
	rc_fake_push(&h, RC_REGISTER)
	rc_fake_push(&h, `{"v":1,"op":"query","slot":0,"pattern":"*"}`)
	testing.expect_value(t, rc_run(&h, b[:]), 1)
	testing.expect_value(t, h.replies[1], `{"v":1,"status":"No_Reply"}`)
}

@(test)
records_cli_session_ends_on_pipe_failure_and_unclean_stop :: proc(t: ^testing.T) {
	shared := []string{"p1"}
	b := rc_test_bindings(shared)
	// The ready reply cannot be written.
	f := rc_fake_make()
	defer rc_fake_destroy(&f)
	f.write_fail = 1
	rc_fake_push(&f, RC_REGISTER)
	rc_fake_push(&f, rc_exec(0, "noko/kv-get", `{"key":"k"}`, `{}`, ``))
	testing.expect_value(t, rc_run(&f, b[:]), 1)
	testing.expect_value(t, f.executes, 0)
	testing.expect_value(t, f.stops, 1)
	// A reply cannot be written after the mutation. Nothing else runs.
	g := rc_fake_make()
	defer rc_fake_destroy(&g)
	g.write_fail = 2
	rc_fake_push(&g, RC_REGISTER)
	rc_fake_push(&g, rc_exec(0, "noko/kv-delete", `{"key":"k"}`, `{}`, `,"expected":1`))
	rc_fake_push(&g, rc_exec(0, "noko/kv-delete", `{"key":"k"}`, `{}`, `,"expected":1`))
	testing.expect_value(t, rc_run(&g, b[:]), 1)
	testing.expect_value(t, g.executes, 1)
	testing.expect_value(t, g.stops, 1)
	// Input that stops mid frame or times out is an IPC failure, not an exit 0.
	for end in ([]Rc_Read{.Failed, .Timeout}) {
		h := rc_fake_make()
		defer rc_fake_destroy(&h)
		h.end = end
		rc_fake_push(&h, RC_REGISTER)
		testing.expect_value(t, rc_run(&h, b[:]), 1)
		testing.expect_value(t, h.stops, 1)
	}
	// A child that is not reaped cleanly makes an otherwise clean run fail.
	s := rc_fake_make()
	defer rc_fake_destroy(&s)
	s.stop_ok = false
	rc_fake_push(&s, RC_REGISTER)
	testing.expect_value(t, rc_run(&s, b[:]), 1)
	testing.expect_value(t, s.stops, 1)
}

@(test)
records_cli_session_rejects_malformed_calls_and_caps_the_count :: proc(t: ^testing.T) {
	shared := []string{"p1"}
	b := rc_test_bindings(shared)
	f := rc_fake_make()
	defer rc_fake_destroy(&f)
	rc_fake_push(&f, RC_REGISTER)
	rc_fake_push(&f, RC_REGISTER)
	rc_fake_push(&f, rc_exec(0, "noko/kv-get", `{"key":"k"}`, `{}`, ``))
	testing.expect_value(t, rc_run(&f, b[:]), 2)
	testing.expect_value(t, f.replies[1], `{"v":1,"status":"Invalid"}`)
	testing.expect_value(t, f.executes, 0)
	testing.expect_value(t, f.stops, 1)
	g := rc_fake_make()
	defer rc_fake_destroy(&g)
	rc_fake_push(&g, RC_REGISTER)
	for _ in 0 ..< RC_MAX_CALLS + 1 {
		rc_fake_push(&g, `{"v":1,"op":"query","slot":0,"pattern":"*"}`)
	}
	testing.expect_value(t, rc_run(&g, b[:]), 2)
	testing.expect_value(t, g.calls, RC_MAX_CALLS)
	testing.expect_value(t, len(g.replies), RC_MAX_CALLS + 2)
	testing.expect_value(t, g.replies[RC_MAX_CALLS + 1], `{"v":1,"status":"Invalid"}`)
}
