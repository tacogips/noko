#+build darwin
#+test
package main

// Native tests of the --loop-views host over real runstore files written by the
// real review host. Expected values are written here by hand from the fixture
// scripts. The IO boundary is counted through the injected source.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import flowapi "../../flowapi"
import runhost "../../runhost"
import rs "../../runtimesession"
import fixture "../../../tests/graphql_loop_views/fixture"

@(private = "file")
Lv_Fault :: enum u8 {None, Lost_Lock, Failed_Close, Refused_Settlement, Failed_Open, Corrupt_Before_Confirm}

@(private = "file")
Lv_Probe :: struct {
	inner:          Loop_Source,
	t:              ^testing.T,
	server:         ^Loop_Server,
	root:           string,
	fault:          Lv_Fault,
	opens, loads:   int,
	confirms:       int,
	closes, reads:  int,
}

@(private = "file")
Lv_World :: struct {
	root:                       string,
	definition:                 string,
	rev2, rev10, rev3, rev4:    u64,
}

@(private = "file")
lv_open :: proc(ctx: rawptr, root: string, allocator: mem.Allocator) -> (rawptr, bool) {
	p := (^Lv_Probe)(ctx)
	p.opens += 1
	if p.fault == .Failed_Open { return nil, false }
	return p.inner.open(p.inner.ctx, root, allocator)
}

@(private = "file")
lv_load :: proc(ctx, handle: rawptr, id, revision: u64, definition: [32]u8, out: ^runhost.Loop_Facts) -> runhost.Loop_Reason {
	p := (^Lv_Probe)(ctx)
	p.loads += 1
	return p.inner.load(p.inner.ctx, handle, id, revision, definition, out)
}

@(private = "file")
lv_confirm :: proc(ctx, handle: rawptr) -> runhost.Loop_Reason {
	p := (^Lv_Probe)(ctx)
	p.confirms += 1
	#partial switch p.fault {
	case .Lost_Lock:
		lv_replace_lock(p.t, p.root)
	case .Corrupt_Before_Confirm:
		_ = lv_damage(p.t, p.root, "/h-0000000000000002/source")
	}
	return p.inner.confirm(p.inner.ctx, handle)
}

@(private = "file")
lv_close :: proc(ctx, handle: rawptr) -> bool {
	p := (^Lv_Probe)(ctx)
	p.closes += 1
	p.reads = (^runhost.Loop_Reader)(handle).file_reads
	if p.fault == .Refused_Settlement { _ = rs.rs_hard_exit(&p.server.session) }
	closed := p.inner.close(p.inner.ctx, handle)
	return closed && p.fault != .Failed_Close
}

// The path borrows the caller's buffer, which also holds a C terminator.
@(private = "file")
lv_path :: proc(t: ^testing.T, buf: []u8, root, suffix: string) -> (string, bool) {
	if !testing.expect(t, len(root) + len(suffix) < len(buf), "loop fixture path is too long") {
		return "", false
	}
	n := copy(buf, root)
	n += copy(buf[n:], suffix)
	buf[n] = 0
	return string(buf[:n]), true
}

@(private = "file")
lv_replace_lock :: proc(t: ^testing.T, root: string) {
	// Replace the permanent lock inode after projection.
	buf: [posix.PATH_MAX]u8
	_, ok := lv_path(t, buf[:], root, "/owner.lock")
	if !ok { return }
	path := cstring(&buf[0])
	if !testing.expect(t, posix.unlink(path) == .OK, "cannot unlink fixture owner lock") { return }
	fd := posix.open(path, {.CREAT, .EXCL, .RDWR}, {.IRUSR, .IWUSR})
	if !testing.expect(t, fd >= 0, "cannot recreate fixture owner lock") { return }
	testing.expect(t, posix.close(fd) == .OK, "cannot close recreated fixture owner lock")
}

@(private = "file")
lv_damage :: proc(t: ^testing.T, root, suffix: string) -> bool {
	buf: [posix.PATH_MAX]u8
	path, ok := lv_path(t, buf[:], root, suffix)
	if !ok { return false }
	if !testing.expect(t, posix.chmod(cstring(&buf[0]), {.IRUSR, .IWUSR}) == .OK,
		"cannot make loop fixture file writable") { return false }
	data, err := os.read_entire_file(path, context.temp_allocator)
	if !testing.expect(t, err == nil && len(data) > 0, "cannot read nonempty loop fixture file") { return false }
	data[len(data) / 2] ~= 1
	return testing.expect(t, os.write_entire_file(path, data) == nil, "cannot write loop fixture corruption")
}

// The definition text lives in the test's temporary allocator.
@(private = "file")
lv_hex :: proc(t: ^testing.T, digest: [32]u8) -> (string, bool) {
	digits := "0123456789abcdef"
	out, err := make([]u8, 2 * len(digest), context.temp_allocator)
	if !testing.expect(t, err == nil, "cannot allocate fixture definition") { return "", false }
	for b, i in digest {
		out[2 * i] = digits[b >> 4]
		out[2 * i + 1] = digits[b & 15]
	}
	return string(out), true
}

@(private = "file")
lv_store :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8, identity: ^Web_Identity) -> (string, bool) {
	return web_fixture_create(t, buf[:], "/loop-views-XXXXXX", identity)
}

// Runs 2 (repaired), 10 (clean), 3 (other verifier contract) and 4 (other source).
@(private = "file")
lv_world :: proc(t: ^testing.T, root: string) -> (Lv_World, bool) {
	two, two_ok := fixture.produce(root, 2, .Repaired)
	ten, ten_ok := fixture.produce(root, 10, .Clean)
	three, three_ok := fixture.produce(root, 3, .Other_Contract)
	four, four_ok := fixture.produce(root, 4, .Other_Source)
	if !testing.expect(t, two_ok && ten_ok && three_ok && four_ok, "fixture runs failed") { return {}, false }
	definition, ok := lv_hex(t, two.identity.definition)
	if !ok { return {}, false }
	return Lv_World{
		root = root, definition = definition,
		rev2 = two.revision, rev10 = ten.revision, rev3 = three.revision, rev4 = four.revision,
	}, true
}

@(private = "file")
Lv_Answer :: struct {
	body:   string,
	probe:  Lv_Probe,
	cause:  runhost.Loop_Reason,
}

// Execute owns settlement. Release a leftover reader only to unwind a failed test.
@(private = "file")
lv_require_released_reader :: proc(t: ^testing.T, server: ^Loop_Server) {
	handle := server.handle
	if handle == nil { return }
	testing.expect(t, handle == nil, "loop request left a store reader open")
	server.handle = nil
	testing.expect(t, server.source.close(server.source.ctx, handle), "cannot close leftover loop reader")
}

// One request through a fresh server, session and source.
@(private = "file")
lv_ask :: proc(
	t: ^testing.T, w: Lv_World, ids, revisions: []u64, query: string, extra := "", fault := Lv_Fault.None,
	uid_skew: u32 = 0, again := false,
) -> Lv_Answer {
	server, alloc_err := new(Loop_Server, context.allocator)
	if !testing.expect(t, alloc_err == nil, "cannot allocate loop server") { return {} }
	defer free(server)
	probe := Lv_Probe{inner = loop_store_source(), t = t, server = server, root = w.root, fault = fault}
	source := Loop_Source{ctx = &probe, open = lv_open, load = lv_load, confirm = lv_confirm, close = lv_close}
	if !testing.expect(t, loop_server_init(server, w.root, w.definition, ids, revisions, source, context.allocator),
		"server init") { return {} }
	defer lv_require_released_reader(t, server)
	server.uid += uid_skew
	testing.expect(t, loop_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session) && rs.rs_identify(&server.session, true))
	body := fmt.tprintf(`{{"query":%q%s}}`, query, extra)
	rounds := 2 if again else 1
	answer: Lv_Answer
	for _ in 0 ..< rounds {
		response, err := loop_server_execute_proc(server, loop_principal(server), transmute([]u8)body, flowapi.service_limits(), context.allocator)
		testing.expect(t, err == .None)
		cloned, clone_err := strings.clone(string(response.body), context.temp_allocator)
		delete(response.body)
		testing.expect(t, rs.rs_invariant(&server.session))
		testing.expect(t, server.handle == nil && server.session.read != .Granted)
		if !testing.expect(t, clone_err == nil, "cannot copy loop response") { return {} }
		answer.body = cloned
	}
	answer.probe = {opens = probe.opens, loads = probe.loads, confirms = probe.confirms,
		closes = probe.closes, reads = probe.reads}
	answer.cause = server.cause
	return answer
}

@(private = "file")
LV_RESOLVER :: `{"data":null,"errors":[{"message":"Resolver failed","extensions":{"code":"RESOLVER"}}]}`
@(private = "file")
LV_FORBIDDEN :: `{"errors":[{"message":"Forbidden","extensions":{"code":"FORBIDDEN"}}]}`

@(test)
loop_serve_parse_accepts_only_the_exact_form :: proc(t: ^testing.T) {
	d := "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	opts, help, ok := loop_serve_parse({"--loop-views", d, "2@7", "10@4096", "--store", "/s", "--once"})
	testing.expect(t, ok && !help && opts.n == 2 && opts.ids[1] == 10 && opts.revisions[1] == 4096)
	_, help, ok = loop_serve_parse({"--loop-views", "--help"})
	testing.expect(t, ok && help)
	bad := [][]string{
		{"--loop-views"}, {"--loop-views", d, "--store", "/s", "--once"},
		{"--loop-views", d, "2@0", "--store", "/s", "--once"}, {"--loop-views", d, "0@1", "--store", "/s", "--once"},
		{"--loop-views", d, "02@1", "--store", "/s", "--once"}, {"--loop-views", d, "2@4097", "--store", "/s", "--once"},
		{"--loop-views", d, "2", "--store", "/s", "--once"}, {"--loop-views", d, "2@1@1", "--store", "/s", "--once"},
		{"--loop-views", d, "2@1", "2@2", "--store", "/s", "--once"}, {"--loop-views", d[:63], "2@1", "--store", "/s", "--once"},
		{"--loop-views", d, "2@1", "--store", "s", "--once"}, {"--loop-views", d, "2@1", "--store", "/s", "--once", "--runtime"},
		{"--loop-views", d, "1@1", "2@1", "3@1", "4@1", "5@1", "6@1", "7@1", "8@1", "9@1", "--store", "/s", "--once"},
	}
	for tail in bad {
		_, _, accepted := loop_serve_parse(tail)
		testing.expectf(t, !accepted, "accepted %v", tail)
	}
}

@(test)
loop_reads_return_independent_expected_values :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	identity: Web_Identity
	root, created := lv_store(t, &buf, &identity)
	if !created { return }
	defer web_fixture_remove(t, cstring(&buf[0]), identity, populated = true)
	w, produced := lv_world(t, root)
	if !produced { return }
	ids := []u64{10, 2}
	revs := []u64{w.rev10, w.rev2}
	evidence := lv_ask(t, w, ids, revs,
		`{ loopEvidence(sessionId: "2") { sessionId revision workflow status steps { stepId executionId status } gates { decision stepId executionId } } }`)
	want := fmt.tprintf(
		`{{"data":{{"loopEvidence":{{"sessionId":"2","revision":"%d","workflow":"%s","status":"succeeded","steps":[` +
		`{{"stepId":1,"executionId":"1","status":"success"}},{{"stepId":2,"executionId":"2","status":"success"}},` +
		`{{"stepId":3,"executionId":"3","status":"success"}},{{"stepId":1,"executionId":"4","status":"success"}},` +
		`{{"stepId":2,"executionId":"5","status":"success"}},{{"stepId":4,"executionId":"6","status":"success"}}],"gates":[` +
		`{{"decision":"rejected","stepId":2,"executionId":"2"}},{{"decision":"passed","stepId":2,"executionId":"5"}},` +
		`{{"decision":"accepted","stepId":4,"executionId":"6"}}]}}}}}}`, w.rev2, w.definition)
	testing.expect_value(t, evidence.body, want)
	testing.expect_value(t, evidence.probe.loads, 1)

	lists := lv_ask(t, w, ids, revs,
		`query($n: Int = 50) { all: loopWorkflowStats { ...T } one: loopWorkflowStats(limit: 1) { ...T } ` +
		`rejected: loopWorkflowStats(gateDecision: "rejected") { ...T } none: loopWorkflowStats(status: "failed") { ...T } ` +
		`loopSessions(limit: $n) { sessionId status gates { decision } } empty: loopSessions(status: "incomplete") { sessionId } } ` +
		`fragment T on LoopWorkflowStats { sessions gates }`)
	testing.expect_value(t, lists.body,
		`{"data":{"all":{"sessions":2,"gates":5},"one":{"sessions":1,"gates":3},"rejected":{"sessions":1,"gates":3},` +
		`"none":{"sessions":0,"gates":0},"loopSessions":[{"sessionId":"2","status":"succeeded","gates":[{"decision":"rejected"},` +
		`{"decision":"passed"},{"decision":"accepted"}]},{"sessionId":"10","status":"succeeded","gates":[{"decision":"passed"},` +
		`{"decision":"accepted"}]}],"empty":[]}}`)
	// Aliases and roots share one load per run.
	testing.expect_value(t, lists.probe.loads, 2)
	testing.expect_value(t, lists.probe.opens, 1)

	diff := lv_ask(t, w, ids, revs,
		`query($id: String!, $base: String!) { loopEvidenceDiff(sessionId: $id, baselineSessionId: $base) { path before after } ` +
		`self: loopEvidenceDiff(sessionId: $id, baselineSessionId: $id) { path } }`,
		`,"variables":{"id":"2","base":"10"}`)
	testing.expect_value(t, diff.body,
		`{"data":{"loopEvidenceDiff":[{"path":"/0/decision","before":"\"passed\"","after":"\"rejected\""},` +
		`{"path":"/1/decision","before":"\"accepted\"","after":"\"passed\""},` +
		`{"path":"/1/executionId","before":"\"3\"","after":"\"5\""},{"path":"/1/stepId","before":"4","after":"2"},` +
		`{"path":"/2","before":null,"after":"{\"decision\":\"accepted\",\"executionId\":\"6\",\"stepId\":4}"}],"self":[]}}`)
	testing.expect_value(t, diff.probe.loads, 2)
}

@(test)
loop_denied_documents_open_no_store :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	identity: Web_Identity
	root, created := lv_store(t, &buf, &identity)
	if !created { return }
	defer web_fixture_remove(t, cstring(&buf[0]), identity, populated = true)
	w, produced := lv_world(t, root)
	if !produced { return }
	ids := []u64{2, 10}
	revs := []u64{w.rev2, w.rev10}
	denied := []string{
		`{ loopEvidence(sessionId: "3") { sessionId } }`,
		`{ loopEvidenceDiff(sessionId: "2", baselineSessionId: "3") { path } }`,
		`{ loopEvidenceDiff(sessionId: "3", baselineSessionId: "2") { path } }`,
		`{ a: loopEvidence(sessionId: "2") { sessionId } b: loopEvidence(sessionId: "3") { sessionId } }`,
		`{ loopEvidence(sessionId: "2") { sessionId } loopEvidence3: loopEvidence(sessionId: "3") @skip(if: true) { sessionId } }`,
		`{ loopSessions(workflow: "0000000000000000000000000000000000000000000000000000000000000000") { sessionId } }`,
	}
	for query in denied {
		answer := lv_ask(t, w, ids, revs, query)
		testing.expectf(t, answer.body == LV_FORBIDDEN, "%s answered %s", query, answer.body)
		testing.expect_value(t, answer.probe.opens, 0)
	}
	// Shape refusals have their own body. One invalid root refuses the batch,
	// even behind an ungranted one or inside a skipped selection.
	invalid := []string{
		`{ loopEvidence(sessionId: "02") { sessionId } }`,
		`{ ...F } fragment F on Query { loopSessions(workflow: "00") { sessionId } }`,
		`{ loopSessions(status: "done") { sessionId } }`,
		`{ loopSessions(gateDecision: "needs_work") { sessionId } }`,
		`{ loopSessions(limit: 0) { sessionId } }`,
		`{ loopWorkflowStats(limit: 51) { gates } }`,
		`{ a: loopEvidence(sessionId: "3") { sessionId } b: loopSessions(limit: 0) { sessionId } }`,
		`{ a: loopSessions { sessionId } b: loopSessions(limit: 51) @skip(if: true) { sessionId } }`,
	}
	for query in invalid {
		answer := lv_ask(t, w, ids, revs, query)
		testing.expectf(t, answer.body == LOOP_INVALID_INPUT, "%s answered %s", query, answer.body)
		testing.expect_value(t, answer.probe.opens, 0)
	}
	other := lv_ask(t, w, ids, revs,
		`query A { loopEvidence(sessionId: "2") { sessionId } } query B { loopEvidence(sessionId: "3") { sessionId } }`,
		`,"operationName":"A"`)
	testing.expect_value(t, other.body, LV_FORBIDDEN)
	testing.expect_value(t, other.probe.opens, 0)
	// An unknown local owner is refused for both operands.
	owner := lv_ask(t, w, ids, revs, `{ loopEvidenceDiff(sessionId: "2", baselineSessionId: "10") { path } }`, uid_skew = 1)
	testing.expect_value(t, owner.body, LV_FORBIDDEN)
	testing.expect_value(t, owner.probe.opens, 0)
	// Skipped roots are authorized but demand nothing.
	skipped := lv_ask(t, w, ids, revs, `{ loopSessions @skip(if: true) { sessionId } }`)
	testing.expect_value(t, skipped.body, `{"data":{}}`)
	testing.expect_value(t, skipped.probe.opens, 0)
	bad := []string{
		`mutation { loopSessions { sessionId } }`, `{ loopEvidence(sessionId: "2") { cost } }`,
		`{ loopSessions(limit: "1") { sessionId } }`, `{ loopSessions(severity: "high") { sessionId } }`,
	}
	for query in bad {
		answer := lv_ask(t, w, ids, revs, query)
		testing.expectf(t, strings.has_prefix(answer.body, `{"errors":`), "%s answered %s", query, answer.body)
		testing.expect_value(t, answer.probe.opens, 0)
	}
}

@(test)
loop_unavailable_reads_publish_nothing_and_never_retry :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	identity: Web_Identity
	root, created := lv_store(t, &buf, &identity)
	if !created { return }
	defer web_fixture_remove(t, cstring(&buf[0]), identity, populated = true)
	w, produced := lv_world(t, root)
	if !produced { return }
	two := `{ a: loopEvidence(sessionId: "2") { sessionId } b: loopEvidence(sessionId: "2") { sessionId } }`
	// Stale revision, another definition and another verifier contract.
	stale := lv_ask(t, w, {2}, {w.rev2 - 1}, two)
	testing.expect_value(t, stale.body, LV_RESOLVER)
	testing.expect_value(t, stale.cause, runhost.Loop_Reason.Stale)
	testing.expect_value(t, stale.probe.loads, 1)
	source := lv_ask(t, w, {4}, {w.rev4}, `{ loopSessions { sessionId } }`)
	testing.expect_value(t, source.body, LV_RESOLVER)
	testing.expect_value(t, source.cause, runhost.Loop_Reason.Mismatch)
	contract := lv_ask(t, w, {2, 3}, {w.rev2, w.rev3}, `{ loopEvidenceDiff(sessionId: "2", baselineSessionId: "3") { path } }`)
	testing.expect_value(t, contract.body, LV_RESOLVER)
	// The absent run is granted, so authorization passes and the store read fails.
	missing := lv_ask(t, w, {99}, {1}, `{ loopEvidence(sessionId: "99") { sessionId } }`)
	testing.expect_value(t, missing.body, LV_RESOLVER)
	testing.expect_value(t, missing.cause, runhost.Loop_Reason.Unavailable)
	// A spent server never reads again, even after a success.
	spent := lv_ask(t, w, {2}, {w.rev2}, two, again = true)
	testing.expect_value(t, spent.body, LV_RESOLVER)
	testing.expect_value(t, spent.probe.opens, 1)
	for fault in ([]Lv_Fault{.Failed_Close, .Refused_Settlement, .Failed_Open}) {
		answer := lv_ask(t, w, {2}, {w.rev2}, two, fault = fault)
		testing.expectf(t, answer.body == LV_RESOLVER, "%v answered %s", fault, answer.body)
		testing.expect_value(t, answer.probe.opens, 1)
	}
	lost := lv_ask(t, w, {2}, {w.rev2}, two, fault = .Lost_Lock)
	testing.expect_value(t, lost.body, LV_RESOLVER)
	testing.expect_value(t, lost.cause, runhost.Loop_Reason.Ownership_Lost)
	replaced := lv_ask(t, w, {2}, {w.rev2}, two, fault = .Corrupt_Before_Confirm)
	testing.expect_value(t, replaced.body, LV_RESOLVER)
	testing.expect_value(t, replaced.probe.confirms, 1)
}

@(test)
loop_invalid_receipt_is_typed_and_stops_the_read :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	identity: Web_Identity
	root, created := lv_store(t, &buf, &identity)
	if !created { return }
	defer web_fixture_remove(t, cstring(&buf[0]), identity, populated = true)
	w, produced := lv_world(t, root)
	if !produced { return }
	if !lv_damage(t, w.root, "/h-0000000000000002/receipt") { return }
	answer := lv_ask(t, w, {2, 10}, {w.rev2, w.rev10}, `{ loopSessions { sessionId } loopWorkflowStats { gates } }`)
	testing.expect_value(t, answer.body, LV_RESOLVER)
	testing.expect_value(t, answer.cause, runhost.Loop_Reason.Invalid_Receipt)
	testing.expect_value(t, answer.probe.loads, 1)
	testing.expect_value(t, answer.probe.reads, 1)
	// A valid receipt of another run is a mismatch, not an invalid receipt.
	path_buf: [posix.PATH_MAX]u8
	other_path, other_ok := lv_path(t, path_buf[:], w.root, "/h-000000000000000a/receipt")
	if !other_ok { return }
	other, err := os.read_entire_file(other_path, context.temp_allocator)
	if !testing.expect(t, err == nil && len(other) > 0, "cannot read replacement loop receipt") { return }
	path, path_ok := lv_path(t, path_buf[:], w.root, "/h-0000000000000002/receipt")
	if !path_ok { return }
	if !testing.expect(t, os.write_entire_file(path, other) == nil) { return }
	swapped := lv_ask(t, w, {2}, {w.rev2}, `{ loopEvidence(sessionId: "2") { sessionId } }`)
	testing.expect_value(t, swapped.cause, runhost.Loop_Reason.Mismatch)
}

// Forwards to backing until the allowance is spent, then every new allocation
// fails. Frees always pass, so the tracked test allocator still sees leaks.
@(private = "file")
Lv_Budget :: struct {
	backing: mem.Allocator,
	left:    int,
	refused: bool,
}

@(private = "file")
lv_budget_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	b := (^Lv_Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if b.left == 0 {
			b.refused = true
			return nil, .Out_Of_Memory
		}
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Both diff directions refuse each unusable operand. Every case uses a fresh
// server, so no refusal depends on an earlier one.
@(test)
loop_both_diff_directions_refuse_and_allocation_failure_publishes_nothing :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	identity: Web_Identity
	root, created := lv_store(t, &buf, &identity)
	if !created { return }
	defer web_fixture_remove(t, cstring(&buf[0]), identity, populated = true)
	w, produced := lv_world(t, root)
	if !produced { return }
	forward := `{ loopEvidenceDiff(sessionId: "2", baselineSessionId: "10") { path } }`
	reverse := `{ loopEvidenceDiff(sessionId: "10", baselineSessionId: "2") { path } }`
	for query in ([]string{forward, reverse}) {
		owner := lv_ask(t, w, {2, 10}, {w.rev2, w.rev10}, query, uid_skew = 1)
		testing.expect_value(t, owner.body, LV_FORBIDDEN)
		testing.expect_value(t, owner.probe.opens, 0)
		ungranted := lv_ask(t, w, {2}, {w.rev2}, query)
		testing.expect_value(t, ungranted.body, LV_FORBIDDEN)
		testing.expect_value(t, ungranted.probe.opens, 0)
		stale_two := lv_ask(t, w, {2, 10}, {w.rev2 - 1, w.rev10}, query)
		testing.expect_value(t, stale_two.body, LV_RESOLVER)
		testing.expect_value(t, stale_two.cause, runhost.Loop_Reason.Stale)
		stale_ten := lv_ask(t, w, {2, 10}, {w.rev2, w.rev10 - 1}, query)
		testing.expect_value(t, stale_ten.body, LV_RESOLVER)
		testing.expect_value(t, stale_ten.cause, runhost.Loop_Reason.Stale)
	}
	// Run 3 has another verifier contract and run 4 another source.
	for other in ([]u64{3, 4}) {
		revision := w.rev3 if other == 3 else w.rev4
		for flip in ([]bool{false, true}) {
			query := fmt.tprintf(
				`{{ loopEvidenceDiff(sessionId: "%d", baselineSessionId: "%d") {{ path }} }}`,
				other if flip else 2, 2 if flip else other)
			answer := lv_ask(t, w, {2, other}, {w.rev2, revision}, query)
			testing.expectf(t, answer.body == LV_RESOLVER, "%s answered %s", query, answer.body)
		}
	}

	// Fail each store-side allocation in turn until one request succeeds.
	want := `{"data":{"loopEvidence":{"sessionId":"2"}}}`
	body := `{"query":"{ loopEvidence(sessionId: \"2\") { sessionId } }"}`
	refusals := 0
	succeeded := false
	for allowance in 0 ..< 4096 {
		budget := Lv_Budget{backing = context.allocator, left = allowance}
		server, alloc_err := new(Loop_Server, context.allocator)
		if !testing.expect(t, alloc_err == nil, "cannot allocate loop server") { return }
		defer free(server)
		if !testing.expect(t, loop_server_init(server, w.root, w.definition, {2}, {w.rev2}, loop_store_source(),
			mem.Allocator{lv_budget_proc, &budget}), "server init") { return }
		defer lv_require_released_reader(t, server)
		testing.expect(t, loop_server_mount_ok(server))
		testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
		testing.expect(t, rs.rs_begin(&server.session) && rs.rs_identify(&server.session, true))
		response, err := loop_server_execute_proc(server, loop_principal(server), transmute([]u8)body,
			flowapi.service_limits(), context.allocator)
		testing.expect(t, err == .None)
		testing.expect(t, server.handle == nil && server.session.read != .Granted)
		testing.expect(t, rs.rs_invariant(&server.session))
		answer := string(response.body)
		if budget.refused && answer != want {
			testing.expectf(t, answer == LV_RESOLVER, "allowance %d answered %s", allowance, answer)
			refusals += 1
		} else {
			testing.expect_value(t, answer, want)
			succeeded = !budget.refused
		}
		delete(response.body)
		if succeeded { break }
	}
	testing.expect(t, succeeded && refusals > 0)
}

@(test)
loop_stopped_runs_keep_rejections_and_never_accept :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	identity: Web_Identity
	root, created := lv_store(t, &buf, &identity)
	if !created { return }
	defer web_fixture_remove(t, cstring(&buf[0]), identity, populated = true)
	repeat, repeat_ok := fixture.produce(root, 5, .Repeat)
	drift, drift_ok := fixture.produce(root, 6, .Drift)
	if !testing.expect(t, repeat_ok && drift_ok) { return }
	definition, definition_ok := lv_hex(t, repeat.identity.definition)
	if !definition_ok { return }
	w := Lv_World{root = root, definition = definition}
	answer := lv_ask(t, w, {5, 6}, {repeat.revision, drift.revision},
		`{ loopSessions { sessionId status gates { decision executionId } } passed: loopSessions(gateDecision: "passed") { sessionId } ` +
		`accepted: loopWorkflowStats(gateDecision: "accepted") { sessions gates } }`)
	testing.expect_value(t, answer.body,
		`{"data":{"loopSessions":[{"sessionId":"5","status":"failed","gates":[{"decision":"rejected","executionId":"2"},` +
		`{"decision":"rejected","executionId":"5"}]},{"sessionId":"6","status":"failed","gates":[{"decision":"passed","executionId":"2"}]}],` +
		`"passed":[{"sessionId":"6"}],"accepted":{"sessions":0,"gates":0}}}`)
}
