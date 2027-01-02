#+test
#+build darwin
package main

// The version two console over a real private instance store, the real engine
// and its journals. A second thread plays the trusted parent. Run with
// ODIN_TEST_THREADS=1 and a private TMPDIR.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import ch "../../consolehost"
import cv "../../consoleview"
import ins "../../instances"
import rh "../../runhost"
import rs "../../runtimesession"
import sa "../../servingadmission"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

@(private = "file")
INV_BEARER :: "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
@(private = "file")
INV_AUTHORITY :: "127.0.0.1:4242"
@(private = "file")
INV_DONE :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"INVENTORY-PRIVATE-MARKER"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
@(private = "file")
INV_FAIL :: `{"format":"noko-local-v1","id":"broken","entryStepId":"s","nodes":[{"id":"n","kind":"fail"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
INV_LIST :: `{"query":"{ consoleInstances { profile revision hasMore items { id workflowId name status active generation running queued scope workflowScope } } }"}`
@(private = "file")
INV_OVERVIEW :: `{"query":"{ opsOverview { revision instances { id status } workflows { sourceId workflowId scope entryStepId steps { id nodeId } nodes { id kind role } } workflowsTruncated runs { instanceId sessionId workflowId status activeStepIds updatedAt } runsTruncated } }"}`

@(private = "file")
Inv_Harness :: struct {
	g:        Gen_Serve,
	console:  ^Console_Host,
	ctl:      [2]posix.FD,
	out:      [2]posix.FD,
	pipe:     [2]posix.FD,
	root:     string,
	dir:      string,
	digests:  [2][2]string, // done and fail: revision, instance
}

@(private = "file")
inv_write_file :: proc(t: ^testing.T, path, data: string) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(cpath, {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600))
	testing.expect(t, fd >= 0)
	testing.expect_value(t, int(posix.write(fd, raw_data(data), c.size_t(len(data)))), len(data))
	posix.close(fd)
}

@(private = "file")
inv_hex :: proc(digest: [32]u8) -> string {
	b := strings.builder_make(context.temp_allocator)
	instance_hex(&b, digest)
	return strings.to_string(b)
}

@(private = "file")
inv_command :: proc(t: ^testing.T, h: ^Inv_Harness, identity, verb: string, operands: []string, want: int) {
	all := make([dynamic]string, context.temp_allocator)
	append(&all, "--identity", identity)
	append(&all, ..operands)
	request, ok := instance_execution_parse(instance_execution_verb(verb), all[:])
	testing.expect(t, ok)
	b := strings.builder_make(context.temp_allocator)
	code, failure := instance_execution({h.root, "local", .User}, request, {}, &b)
	testing.expect_value(t, failure, "")
	testing.expect_value(t, code, want)
}

// Create, select and run one instance through the real command path.
@(private = "file")
inv_instance :: proc(t: ^testing.T, h: ^Inv_Harness, identity, workflow, file: string, run_code: int, display := "") {
	definition := fmt.tprintf("%s/%s", h.dir, file)
	label := display if display != "" else identity
	r := ins.execute({h.root, "local", .User}, {verb = .Create, identity = identity, workflow = workflow, display_name = label, definition = definition})
	testing.expect_value(t, r.error, ins.Error.None)
	ins.result_release(&r)
	inv_command(t, h, identity, "reload", {"--if-revision", "1", "--definition", definition}, 0)
	if run_code >= 0 { inv_command(t, h, identity, "run", {"--if-revision", "1", "--wait"}, run_code) }
}

@(private = "file")
inv_init :: proc(t: ^testing.T, h: ^Inv_Harness, allow: []string, nest: []string = nil) {
	base := posix.getenv("TMPDIR")
	if base == nil { testing.fail_now(t, "TMPDIR is required") }
	resolved: [1024]u8
	if posix.realpath(base, raw_data(resolved[:])) == nil { testing.fail_now(t, "TMPDIR is unresolved") }
	buf: [1100]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/inventory.XXXXXX", string(cstring(raw_data(resolved[:])))))
	if posix.mkdtemp(raw_data(buf[:])) == nil { testing.fail_now(t, "cannot create the private directory") }
	h.dir = strings.clone(string(buf[:n]), context.temp_allocator)
	for level in nest {
		h.dir = fmt.tprintf("%s/%s", h.dir, level)
		testing.expect(t, posix.mkdir(strings.clone_to_cstring(h.dir, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	}
	h.root = fmt.tprintf("%s/store", h.dir)
	testing.expect(t, posix.mkdir(strings.clone_to_cstring(h.root, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	for source, i in ([2]string{INV_DONE, INV_FAIL}) {
		inv_write_file(t, fmt.tprintf("%s/%s", h.dir, "done.json" if i == 0 else "fail.json"), source)
		revision, instance, ok := rh.pinned_digests(transmute([]u8)source, context.allocator)
		testing.expect(t, ok)
		h.digests[i] = {inv_hex(revision), inv_hex(instance)}
	}

	testing.expect(t, posix.pipe(&h.ctl) == .OK && posix.pipe(&h.out) == .OK && posix.pipe(&h.pipe) == .OK)
	state, state_ok := sa.init(3)
	testing.expect(t, state_ok)
	h.g.st = state
	h.g.generation, h.g.root, h.g.run_id = 3, h.root, 7
	h.g.in_fd, h.g.out_fd = c.int(h.ctl[0]), c.int(h.out[1])
	h.g.fixed_clock, h.g.clock = true, 1000
	h.g.authority_len = catalog_serve_authority(h.g.authority[:], 4242)

	h.console = new(Console_Host)
	h.console.g, h.console.profile = &h.g, "local"
	h.console.read, h.console.terminal = console_read_confirmed, console_terminal_confirmed
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "noko-console-grant-v2\nscope\tconsole-read\nprofile\tlocal\ngeneration\t3\nrun\t7\nbearer\t")
	strings.write_string(&b, INV_BEARER)
	strings.write_string(&b, "\ntarget\tuser\nhistories\t1\n")
	for id in allow {
		strings.write_string(&b, "allow\t")
		strings.write_string(&b, id)
		strings.write_byte(&b, '\n')
	}
	size := copy(h.console.frame[:], strings.to_string(b))
	testing.expect(t, ch.launch_v2_decode(string(h.console.frame[:size]), &h.console.v2))
	h.console.version = .V2
	h.console.channel = {fd = c.int(h.pipe[0])}
	copy(h.g.token[:], h.console.v2.bearer)
	h.console.inventory = new(Console_Inventory)
	testing.expect(t, console_attach_inventory(h.console))
	h.g.console, h.g.executor = rawptr(h.console), console_execute
}

@(private = "file")
inv_destroy :: proc(h: ^Inv_Harness) {
	for fd in ([6]posix.FD{h.ctl[0], h.ctl[1], h.out[0], h.out[1], h.pipe[0], h.pipe[1]}) { posix.close(fd) }
	free(h.console.inventory)
	free(h.console)
}

@(private = "file")
Inv_Parent :: struct {
	out_fd, write_fd: c.int,
	line, bytes:      string,
	saw:              bool,
}

@(private = "file")
inv_parent_main :: proc(t: ^thread.Thread) {
	p := cast(^Inv_Parent)t.data
	buf: [4096]u8
	total := 0
	for _ in 0 ..< 500 {
		pfd := Gen_Pollfd{fd = p.out_fd, events = GEN_POLLIN}
		if gen_poll(&pfd, 1, 10) != 1 { continue }
		got := gen_read_fd(p.out_fd, &buf[total], uint(len(buf) - total))
		if got <= 0 { break }
		total += got
		if strings.contains(string(buf[:total]), p.line) {
			p.saw = true
			break
		}
	}
	// Always answer so a failed expectation can never leave the host waiting.
	head := [4]u8{0, 0, u8(len(p.bytes) >> 8), u8(len(p.bytes))}
	_ = gen_write_fd(p.write_fd, &head[0], 4)
	_ = gen_write_fd(p.write_fd, raw_data(p.bytes), uint(len(p.bytes)))
}

// Admit the next call the way the generation loop does.
@(private = "file")
inv_admit :: proc(t: ^testing.T, h: ^Inv_Harness) -> rawptr {
	h.g.calls += 1
	h.g.ordinal = u64(h.g.calls)
	h.g.call_started = gen_clock(&h.g)
	ready := runtime_server_init(&h.g.conn, h.root, 7, gen_read, rawptr(&h.g)) &&
		rs.rs_prepare(&h.g.conn.session, true) && rs.rs_bind(&h.g.conn.session, true) && rs.rs_begin(&h.g.conn.session)
	testing.expect(t, ready)
	headers := [3]transport.Header{
		{"Host", INV_AUTHORITY},
		{"Authorization", strings.concatenate({"Bearer ", INV_BEARER}, context.temp_allocator)},
		{"X-Noko-Generation", "3"},
	}
	principal, ok := gen_identify(rawptr(&h.g), headers[:], context.temp_allocator)
	testing.expect(t, ok)
	return principal
}

// The parent answers the request of the admitted call.
@(private = "file")
inv_parent_start :: proc(h: ^Inv_Harness, parent: ^Inv_Parent, operation, records: string) -> ^thread.Thread {
	parent^ = {
		out_fd = c.int(h.out[0]),
		write_fd = c.int(h.pipe[1]),
		line = fmt.tprintf("INVENTORY 3 %d %s\n", h.g.calls, operation),
		bytes = fmt.tprintf("noko-console-inventory-v2\nrequest\tlocal\tuser\t3\t%d\t%s\n%s", h.g.calls, operation, records),
	}
	worker := thread.create(inv_parent_main)
	worker.data = parent
	thread.start(worker)
	return worker
}

@(private = "file")
inv_parent_join :: proc(t: ^testing.T, parent: ^Inv_Parent, worker: ^thread.Thread) {
	thread.join(worker)
	thread.destroy(worker)
	testing.expect(t, parent.saw)
}

@(private = "file")
inv_end :: proc(h: ^Inv_Harness) {
	gen_call_end(&h.g, .None)
	gen_conn_release(&h.g)
}

// One call. An empty operation means no request is expected.
@(private = "file")
inv_call :: proc(t: ^testing.T, h: ^Inv_Harness, body: string, operation := "", records := "") -> string {
	principal := inv_admit(t, h)
	parent: Inv_Parent
	worker: ^thread.Thread
	if operation != "" { worker = inv_parent_start(h, &parent, operation, records) }
	response, err := console_execute(rawptr(&h.g), principal, transmute([]u8)body, runtime_limits(), context.allocator)
	text := strings.clone(string(response.body), context.temp_allocator) if err == .None else ""
	gql.destroy_response(&response, context.allocator)
	if worker != nil { inv_parent_join(t, &parent, worker) }
	inv_end(h)
	testing.expect(t, !strings.contains(text, "INVENTORY-PRIVATE-MARKER") && !strings.contains(text, INV_BEARER))
	testing.expect(t, !strings.contains(text, h.dir))
	return text
}

// Membership records of one load. A row is "identity rowRevision digest".
@(private = "file")
Inv_Row :: struct {
	id:     string,
	rows:   int,
	which:  int, // digest set
	owner:  string,
}

@(private = "file")
inv_load :: proc(h: ^Inv_Harness, revision: int, rows: []Inv_Row) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "publication\tload\t%d\n", revision)
	for r in rows { fmt.sbprintf(&b, "member\t%s\t%d\tuser\t%s\t%s\n", r.id, r.rows, h.digests[r.which][0], h.digests[r.which][1]) }
	for r in rows { fmt.sbprintf(&b, "meta\t%s\t%s\tdirectory\t0\t1\n", r.id, "src-report" if r.which == 0 else "src-broken") }
	for r in rows { fmt.sbprintf(&b, "controller\t%s\t%s\t%s\n", r.id, r.id, r.owner) }
	return strings.to_string(b)
}

@(private = "file")
INV_THREE := [3]Inv_Row{{"alpha", 1, 0, "self"}, {"beta", 1, 1, "11"}, {"delta", 1, 0, "12"}}

// beta is observed stopped and delta belongs to another live controller.
@(private = "file")
INV_BETA_SAMPLE :: "sample\tbeta\t11\t0\t0\t0\t0\t0\n"
@(private = "file")
INV_SAMPLES :: INV_BETA_SAMPLE + "sample\tdelta\t12\t1\t1\t4\t2\t1\n"

@(private = "file")
inv_evidence :: proc(t: ^testing.T, h: ^Inv_Harness) -> string {
	causes: [2]string
	for &cause, i in causes {
		receipt, ok := console_read_confirmed(nil, fmt.tprintf("%s/run-%d", h.root, i + 1), u64(i + 1))
		testing.expect(t, ok)
		cause = receipt.cause
	}
	testing.expect(t, causes[0] != causes[1])
	return fmt.tprintf("source\talpha\tReport\t\nsource\tbeta\tBroken\t\nsource\tdelta\tReport\t\n" +
		"run\tbeta\t2\t1\t%s\t\t2026-12-01T00:00:02Z\nrun\talpha\t1\t1\t%s\t\t2026-12-01T00:00:01Z\ntruncated\t0\t0\n", causes[1], causes[0])
}

@(private = "file")
inv_store :: proc(t: ^testing.T, h: ^Inv_Harness) {
	inv_instance(t, h, "alpha", "report", "done.json", 0)
	inv_instance(t, h, "beta", "broken", "fail.json", 1)
	// Never granted. Its run takes session 3.
	inv_instance(t, h, "gamma", "report", "done.json", 0)
	inv_instance(t, h, "delta", "report", "done.json", -1)
}

@(private = "file")
inv_has :: proc(t: ^testing.T, text: string, parts: []string, loc := #caller_location) {
	for part in parts { testing.expectf(t, strings.contains(text, part), "missing %s in %s", part, text, loc = loc) }
}

@(private = "file")
inv_refused :: proc(t: ^testing.T, text: string, loc := #caller_location) {
	testing.expect(t, strings.contains(text, `"data":null`) && strings.contains(text, `"RESOLVER"`), text, loc = loc)
}

@(test)
console_inventory_lists_only_granted_rows_from_the_durable_store :: proc(t: ^testing.T) {
	h: Inv_Harness
	inv_init(t, &h, {"delta", "alpha", "absent", "beta"})
	defer inv_destroy(&h)
	inv_store(t, &h)
	three := INV_THREE
	list := inv_call(t, &h, INV_LIST, "list", strings.concatenate({inv_load(&h, 1, three[:]), INV_SAMPLES}, context.temp_allocator))
	inv_has(t, list, {
		`"revision":1,"hasMore":false,"items":[{"id":"alpha","workflowId":"report","name":"alpha","status":"running","active":true,"generation":"3","running":1,"queued":0,"scope":"user","workflowScope":"user"},{"id":"beta","workflowId":"broken","name":"beta","status":"stopped","active":false,"generation":null,"running":0,"queued":0,`,
		`{"id":"delta","workflowId":"report","name":"delta","status":"running","active":true,"generation":"4","running":2,"queued":1,`,
	})
	testing.expect(t, !strings.contains(list, "gamma"))

	reuse := strings.concatenate({"publication\treuse\t1\n", INV_SAMPLES}, context.temp_allocator)
	hidden := inv_call(t, &h, `{"query":"{ consoleInstance(identity: \"gamma\") { revision item { id } } }"}`, "detail", reuse)
	absent := inv_call(t, &h, `{"query":"{ consoleInstance(identity: \"zzz\") { revision item { id } } }"}`, "detail", reuse)
	testing.expect_value(t, hidden, absent)
	inv_has(t, hidden, {`{"revision":1,"item":null}`})
	found := inv_call(t, &h, `{"query":"{ consoleInstance(identity: \"delta\") { item { id running } } }"}`, "detail", reuse)
	inv_has(t, found, {`{"item":{"id":"delta","running":2}}`})

	first := inv_call(t, &h, `{"query":"{ consoleInstances(limit: 1) { hasMore items { id } } }"}`, "list", reuse)
	inv_has(t, first, {`{"hasMore":true,"items":[{"id":"alpha"}]}`})
	// A cursor that names no row still compares by bytes.
	middle := inv_call(t, &h, `{"query":"{ consoleInstances(after: \"b\", limit: 2) { hasMore items { id } } }"}`, "list", reuse)
	inv_has(t, middle, {`{"hasMore":false,"items":[{"id":"beta"},{"id":"delta"}]}`})
	past := inv_call(t, &h, `{"query":"{ consoleInstances(after: \"delta\") { hasMore items { id } } }"}`, "list", reuse)
	inv_has(t, past, {`{"hasMore":false,"items":[]}`})

	// A hidden edit changes nothing observable, also across an explicit load.
	r := ins.execute({h.root, "local", .User}, {verb = .Update, identity = "gamma", display_name = "Changed", expected = 1})
	testing.expect_value(t, r.error, ins.Error.None)
	ins.result_release(&r)
	again := inv_call(t, &h, INV_LIST, "list", strings.concatenate({inv_load(&h, 2, three[:]), INV_SAMPLES}, context.temp_allocator))
	want, _ := strings.replace(list, `"revision":1`, `"revision":2`, 1, context.temp_allocator)
	testing.expect_value(t, again, want)
}

@(test)
console_inventory_overview_joins_real_runs_across_instances :: proc(t: ^testing.T) {
	h: Inv_Harness
	inv_init(t, &h, {"alpha", "beta", "delta"})
	defer inv_destroy(&h)
	inv_store(t, &h)
	three := INV_THREE
	evidence := inv_evidence(t, &h)
	text := inv_call(t, &h, INV_OVERVIEW, "overview", strings.concatenate({inv_load(&h, 1, three[:]), INV_SAMPLES, evidence}, context.temp_allocator))
	inv_has(t, text, {
		`"workflows":[{"sourceId":"src-broken","workflowId":"broken",`,
		`{"sourceId":"src-report","workflowId":"report","scope":"user","entryStepId":"s","steps":[{"id":"s","nodeId":"n"}],"nodes":[{"id":"n","kind":"literal","role":"compute"}]}]`,
		`"runs":[{"instanceId":"beta","sessionId":"2","workflowId":"broken",`,
		`{"instanceId":"alpha","sessionId":"1","workflowId":"report",`,
		`"runsTruncated":false`,
	})
	testing.expect(t, !strings.contains(text, `"sessionId":"3"`) && !strings.contains(text, "gamma"), text)
	testing.expect_value(t, strings.count(text, `"workflowId":"report","scope"`), 1)

	// Missing run evidence is never an empty history.
	missing := inv_call(t, &h, INV_OVERVIEW, "overview", strings.concatenate({"publication\treuse\t1\n", INV_SAMPLES,
		"source\talpha\tReport\t\nsource\tbeta\tBroken\t\nsource\tdelta\tReport\t\ntruncated\t0\t0\n"}, context.temp_allocator))
	inv_refused(t, missing)
	// The pipe stays synchronized after an inadmissible reply.
	recovered := inv_call(t, &h, INV_OVERVIEW, "overview", strings.concatenate({"publication\treuse\t1\n", INV_SAMPLES, evidence}, context.temp_allocator))
	testing.expect_value(t, recovered, text)
}

@(test)
console_inventory_refuses_without_effect :: proc(t: ^testing.T) {
	h: Inv_Harness
	inv_init(t, &h, {"alpha", "beta", "delta"})
	defer inv_destroy(&h)
	inv_store(t, &h)
	three := INV_THREE

	// Arguments are refused before any request.
	for body in ([]string{
		`{"query":"{ consoleInstances(limit: 0) { revision } }"}`,
		`{"query":"{ consoleInstances(limit: 33) { revision } }"}`,
		`{"query":"{ consoleInstances(after: \"a b\") { revision } }"}`,
		`{"query":"mutation { consoleInstances { revision } }"}`,
	}) {
		testing.expect(t, strings.contains(inv_call(t, &h, body), `"errors"`))
	}
	testing.expect_value(t, h.console.requests, 0)
	// Nothing can be reused before a load.
	inv_refused(t, inv_call(t, &h, INV_LIST, "list", strings.concatenate({"publication\treuse\t0\n", INV_SAMPLES}, context.temp_allocator)))

	twice := [3]Inv_Row{three[0], three[0], three[1]}
	inv_refused(t, inv_call(t, &h, INV_LIST, "list", strings.concatenate({inv_load(&h, 1, twice[:]), INV_SAMPLES}, context.temp_allocator)))
	testing.expect(t, !h.console.publication.published)
	good := inv_call(t, &h, INV_LIST, "list", strings.concatenate({inv_load(&h, 1, three[:]), INV_SAMPLES}, context.temp_allocator))
	inv_has(t, good, {`"revision":1`})

	// An edit keeps the prior publication until a newer load succeeds.
	r := ins.execute({h.root, "local", .User}, {verb = .Update, identity = "alpha", display_name = "Renamed", expected = 1})
	testing.expect_value(t, r.error, ins.Error.None)
	ins.result_release(&r)
	reuse := strings.concatenate({"publication\treuse\t1\n", INV_SAMPLES}, context.temp_allocator)
	testing.expect_value(t, inv_call(t, &h, INV_LIST, "list", reuse), good)
	inv_refused(t, inv_call(t, &h, INV_LIST, "list", strings.concatenate({inv_load(&h, 2, three[:]), INV_SAMPLES}, context.temp_allocator)))
	newer := three
	newer[0].rows = 2
	inv_refused(t, inv_call(t, &h, INV_LIST, "list", strings.concatenate({inv_load(&h, 1, newer[:]), INV_SAMPLES}, context.temp_allocator)))
	testing.expect_value(t, inv_call(t, &h, INV_LIST, "list", reuse), good)
	renamed := inv_call(t, &h, INV_LIST, "list", strings.concatenate({inv_load(&h, 2, newer[:]), INV_SAMPLES}, context.temp_allocator))
	inv_has(t, renamed, {`"revision":2`, `"name":"Renamed"`})
	testing.expect(t, !h.console.channel.fenced)

	// A reply for another operation desynchronizes and fences the pipe.
	inv_refused(t, inv_call(t, &h, INV_LIST, "list", "publication\treuse\t2\nsurplus\t1\n"))
	testing.expect(t, h.console.channel.fenced)
	requests := h.console.requests
	inv_refused(t, inv_call(t, &h, INV_LIST))
	testing.expect_value(t, h.console.requests, requests)
}

// A request arena that fails after a fixed number of allocations.
@(private = "file")
Inv_Budget :: struct {
	left:    int,
	backing: mem.Allocator,
}

@(private = "file")
inv_budget_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	budget := cast(^Inv_Budget)data
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		if budget.left == 0 { return nil, .Out_Of_Memory }
		budget.left -= 1
	}
	return budget.backing.procedure(budget.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Counts the reads of an overview and damages what the terminal sample says.
@(private = "file")
Inv_Fault :: enum u8 {
	None,
	Other_Head, // a head that ended otherwise than the record says
	No_Cause,
	Wrong_Pin, // another plan instance is asked for
	Unconfirmed,
}

@(private = "file")
Inv_Reads :: struct {
	fault:             Inv_Fault,
	terminal, generic: int,
}

@(private = "file")
inv_counted_read :: proc(ctx: rawptr, root: string, id: u64) -> (Console_Receipt, bool) {
	(^Inv_Reads)(ctx).generic += 1
	return console_read_confirmed(nil, root, id)
}

@(private = "file")
inv_counted_terminal :: proc(ctx: rawptr, root: string, id: u64, revision, instance: [32]u8) -> rh.Pinned_Terminal {
	reads := (^Inv_Reads)(ctx)
	reads.terminal += 1
	asked := instance
	if reads.fault == .Wrong_Pin { asked[0] ~= 1 }
	out := console_terminal_confirmed(nil, root, id, revision, asked)
	#partial switch reads.fault {
	case .Other_Head: out.end, out.cause = .Cancelled, .Cancelled
	case .No_Cause: out.cause = .None
	case .Unconfirmed: out = {end = .Unconfirmed}
	}
	return out
}

// The generation retires while the host is reading run stores.
@(private = "file")
inv_retiring_terminal :: proc(ctx: rawptr, root: string, id: u64, revision, instance: [32]u8) -> rh.Pinned_Terminal {
	g := cast(^Gen_Serve)ctx
	sync.mutex_lock(&g.mu)
	sa.retire(&g.st)
	sync.mutex_unlock(&g.mu)
	return console_terminal_confirmed(nil, root, id, revision, instance)
}

@(private = "file")
inv_records :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}

@(test)
console_inventory_ignores_other_scopes_profiles_and_removed_rows :: proc(t: ^testing.T) {
	h: Inv_Harness
	inv_init(t, &h, {"alpha", "beta"})
	defer inv_destroy(&h)
	inv_instance(t, &h, "alpha", "report", "done.json", -1)
	inv_instance(t, &h, "beta", "broken", "fail.json", -1)
	definition := fmt.tprintf("%s/done.json", h.dir)
	for target, i in ([2]ins.Target{{h.root, "local", .Project}, {h.root, "other", .User}}) {
		r := ins.execute(target, {verb = .Create, identity = "alpha", workflow = "report", display_name = "Elsewhere" if i == 0 else "Foreign", definition = definition})
		testing.expect_value(t, r.error, ins.Error.None)
		ins.result_release(&r)
	}
	three := INV_THREE
	both := [2]Inv_Row{three[0], three[1]}
	list := inv_call(t, &h, INV_LIST, "list", inv_records(inv_load(&h, 1, both[:]), INV_BETA_SAMPLE))
	inv_has(t, list, {`{"id":"alpha","workflowId":"report","name":"alpha",`, `{"id":"beta",`})
	inv_has(t, list, {
		`{"data":{"consoleInstances":{"profile":"local","revision":1,"hasMore":false,"items":[{"id":"alpha","workflowId":"report","name":"alpha","status":"running","active":true,"generation":"3","running":1,"queued":0,"scope":"user","workflowScope":"user"},{"id":"beta","workflowId":"broken","name":"beta","status":"stopped","active":false,"generation":null,"running":0,"queued":0,"scope":"user","workflowScope":"user"}]}}`,
	})
	testing.expect(t, !strings.contains(list, `"errors"`), list)
	testing.expect(t, !strings.contains(list, "Elsewhere") && !strings.contains(list, "Foreign"), list)

	r := ins.execute({h.root, "local", .User}, {verb = .Remove, identity = "beta", expected = 1})
	testing.expect_value(t, r.error, ins.Error.None)
	ins.result_release(&r)
	// Membership that still names the removed row no longer matches the store.
	stale := inv_call(t, &h, INV_LIST, "list", inv_records(inv_load(&h, 2, both[:]), INV_BETA_SAMPLE))
	inv_refused(t, stale)
	inv_has(t, stale, {`"path":["consoleInstances"]`})
	testing.expect_value(t, h.console.publication.value.revision, i64(1))
	left := inv_call(t, &h, INV_LIST, "list", inv_load(&h, 2, both[:1]))
	inv_has(t, left, {`"revision":2`, `"items":[{"id":"alpha",`})
	testing.expect(t, !strings.contains(left, "beta"), left)
	testing.expect(t, !strings.contains(left, "Elsewhere") && !strings.contains(left, "Foreign"), left)

	// The excluded rows stay readable through their own service targets.
	for target, i in ([2]ins.Target{{h.root, "local", .Project}, {h.root, "other", .User}}) {
		shown := ins.execute(target, {verb = .Show, identity = "alpha"})
		testing.expect_value(t, shown.error, ins.Error.None)
		testing.expect_value(t, len(shown.items), 1)
		if len(shown.items) == 1 {
			testing.expect_value(t, ins.text_string(&shown.items[0].display_name), "Elsewhere" if i == 0 else "Foreign")
		}
		ins.result_release(&shown)
	}
}

@(test)
console_inventory_refuses_an_aliased_controller_and_a_missing_sample :: proc(t: ^testing.T) {
	h: Inv_Harness
	inv_init(t, &h, {"alpha", "beta"})
	defer inv_destroy(&h)
	inv_instance(t, &h, "alpha", "report", "done.json", -1)
	inv_instance(t, &h, "beta", "broken", "fail.json", -1)

	// Two live rows may not share the reader. inv_call checks the parent saw each request.
	aliased := [2]Inv_Row{{"alpha", 1, 0, "self"}, {"beta", 1, 1, "self"}}
	inv_refused(t, inv_call(t, &h, INV_LIST, "list", inv_load(&h, 1, aliased[:])))
	testing.expect(t, !h.console.publication.published)

	three := INV_THREE
	paired := [2]Inv_Row{three[0], three[1]}
	good := inv_call(t, &h, INV_LIST, "list", inv_records(inv_load(&h, 1, paired[:]), INV_BETA_SAMPLE))
	inv_has(t, good, {`"revision":1`, `{"id":"alpha",`, `{"id":"beta",`})

	// An external owner without its sample is not assumed stopped.
	inv_refused(t, inv_call(t, &h, INV_LIST, "list", inv_load(&h, 2, paired[:])))
	testing.expect_value(t, h.console.publication.value.revision, i64(1))
	testing.expect_value(t, inv_call(t, &h, INV_LIST, "list", inv_records("publication\treuse\t1\n", INV_BETA_SAMPLE)), good)
}

@(test)
console_inventory_keeps_two_stores_and_deep_paths_apart :: proc(t: ^testing.T) {
	north, south := new(Inv_Harness), new(Inv_Harness)
	defer { free(north); free(south) }
	inv_init(t, north, {"alpha", "beta"})
	defer inv_destroy(north)
	inv_init(t, south, {"alpha", "beta"}, {"a deeper level with spaces", "and one more level"})
	defer inv_destroy(south)
	for h, i in ([2]^Inv_Harness{north, south}) {
		inv_instance(t, h, "alpha", "report", "done.json", -1, "North alpha" if i == 0 else "South alpha")
		inv_instance(t, h, "beta", "broken", "fail.json", -1, "North beta" if i == 0 else "South beta")
	}

	three := INV_THREE
	paired := [2]Inv_Row{three[0], three[1]}
	first := inv_call(t, north, INV_LIST, "list", inv_records(inv_load(north, 1, paired[:]), INV_BETA_SAMPLE))
	inv_has(t, first, {`"name":"North alpha"`, `"name":"North beta"`})
	testing.expect(t, !strings.contains(first, "South"), first)
	second := inv_call(t, south, INV_LIST, "list", inv_records(inv_load(south, 1, paired[:]), INV_BETA_SAMPLE))
	inv_has(t, second, {`"name":"South alpha"`, `"name":"South beta"`})
	testing.expect(t, !strings.contains(second, "North"), second)

	r := ins.execute({north.root, "local", .User}, {verb = .Remove, identity = "beta", expected = 1})
	testing.expect_value(t, r.error, ins.Error.None)
	ins.result_release(&r)
	left := inv_call(t, north, INV_LIST, "list", inv_load(north, 2, paired[:1]))
	inv_has(t, left, {`"revision":2`, `"name":"North alpha"`})
	testing.expect(t, !strings.contains(left, "beta") && !strings.contains(left, "South"), left)
	kept := inv_call(t, south, INV_LIST, "list", inv_records(inv_load(south, 2, paired[:]), INV_BETA_SAMPLE))
	inv_has(t, kept, {`"revision":2`, `"name":"South beta"`})
	testing.expect(t, !strings.contains(kept, "North"), kept)
}

@(test)
console_inventory_overview_bounds_the_runs_of_one_instance :: proc(t: ^testing.T) {
	TOTAL :: cv.MAX_RUNS + 1
	h: Inv_Harness
	inv_init(t, &h, {"alpha"})
	defer inv_destroy(&h)
	inv_instance(t, &h, "alpha", "report", "done.json", 0)
	for _ in 1 ..< TOTAL { inv_command(t, &h, "alpha", "run", {"--if-revision", "1", "--wait"}, 0) }
	receipt, ok := console_read_confirmed(nil, fmt.tprintf("%s/run-1", h.root), 1)
	testing.expect(t, ok)
	rows := [1]Inv_Row{{"alpha", 1, 0, "self"}}
	// The newest sessions up to the bound, then one record short of them.
	full, short := strings.builder_make(context.temp_allocator), strings.builder_make(context.temp_allocator)
	for b, i in ([2]^strings.Builder{&full, &short}) {
		strings.write_string(b, "source\talpha\tReport\t\n")
		for session := TOTAL; session > 1 + i; session -= 1 {
			fmt.sbprintf(b, "run\talpha\t%d\t1\t%s\t\t2026-12-01T00:00:00Z\n", session, receipt.cause)
		}
		strings.write_string(b, "truncated\t0\t0\n")
	}
	text := inv_call(t, &h, INV_OVERVIEW, "overview", inv_records(inv_load(&h, 1, rows[:]), strings.to_string(full)))
	inv_has(t, text, {`"runs":[{"instanceId":"alpha","sessionId":"33",`, `"sessionId":"2",`, `"runsTruncated":true`})
	testing.expect_value(t, strings.count(text, `"instanceId":"alpha"`), cv.MAX_RUNS)
	testing.expect(t, !strings.contains(text, `"sessionId":"1",`), text)
	// Truncation never excuses a missing record of the returned prefix.
	inv_refused(t, inv_call(t, &h, INV_OVERVIEW, "overview", inv_records("publication\treuse\t1\n", strings.to_string(short))))
}

@(test)
console_inventory_refuses_bad_run_evidence_and_keeps_the_publication :: proc(t: ^testing.T) {
	h: Inv_Harness
	inv_init(t, &h, {"alpha", "beta", "delta"})
	defer inv_destroy(&h)
	inv_store(t, &h)
	three := INV_THREE
	evidence := inv_evidence(t, &h)
	reuse := inv_records("publication\treuse\t1\n", INV_SAMPLES)
	good := inv_call(t, &h, INV_LIST, "list", inv_records(inv_load(&h, 1, three[:]), INV_SAMPLES))

	// Both shown runs have ended: one terminal sample each and no other read.
	reads := Inv_Reads{}
	h.console.read, h.console.terminal, h.console.read_ctx = inv_counted_read, inv_counted_terminal, rawptr(&reads)
	for fault in ([4]Inv_Fault{.Other_Head, .No_Cause, .Wrong_Pin, .Unconfirmed}) {
		reads = {fault = fault}
		inv_refused(t, inv_call(t, &h, INV_OVERVIEW, "overview", inv_records(inv_load(&h, 2, three[:]), INV_SAMPLES, evidence)))
		testing.expect(t, reads.terminal == 1 && reads.generic == 0)
		testing.expect_value(t, inv_call(t, &h, INV_LIST, "list", reuse), good)
	}
	reads = {}
	counted := inv_call(t, &h, INV_OVERVIEW, "overview", inv_records(reuse, evidence))
	inv_has(t, counted, {`"sessionId":"2"`, `"sessionId":"1"`})
	testing.expect(t, reads.terminal == 2 && reads.generic == 0)
	h.console.read, h.console.terminal, h.console.read_ctx = console_read_confirmed, console_terminal_confirmed, nil

	// A status that contradicts the receipt, then another admission revision.
	for wrong in ([2]string{"run\tbeta\t2\t1\tx", "run\tbeta\t2\t9\t"}) {
		bad, _ := strings.replace(evidence, "run\tbeta\t2\t1\t", wrong, 1, context.temp_allocator)
		testing.expect(t, bad != evidence)
		inv_refused(t, inv_call(t, &h, INV_OVERVIEW, "overview", inv_records(reuse, bad)))
	}
	recovered := inv_call(t, &h, INV_OVERVIEW, "overview", inv_records(reuse, evidence))
	inv_has(t, recovered, {`"sessionId":"2"`, `"sessionId":"1"`})
}

@(test)
console_inventory_keeps_the_prior_publication_over_a_corrupt_store :: proc(t: ^testing.T) {
	h: Inv_Harness
	inv_init(t, &h, {"alpha", "beta", "delta"})
	defer inv_destroy(&h)
	inv_store(t, &h)
	three := INV_THREE
	evidence := inv_evidence(t, &h)
	reuse := inv_records("publication\treuse\t1\n", INV_SAMPLES)
	good := inv_call(t, &h, INV_LIST, "list", inv_records(inv_load(&h, 1, three[:]), INV_SAMPLES))

	image := strings.clone_to_cstring(fmt.tprintf("%s/%s", h.root, ins.IMAGE_NAME), context.temp_allocator)
	kept := strings.clone_to_cstring(fmt.tprintf("%s/instances.kept", h.root), context.temp_allocator)
	testing.expect(t, posix.rename(image, kept) == 0)
	inv_write_file(t, string(image), "not a database")
	inv_refused(t, inv_call(t, &h, INV_LIST, "list", inv_records(inv_load(&h, 2, three[:]), INV_SAMPLES)))
	inv_refused(t, inv_call(t, &h, INV_OVERVIEW, "overview", inv_records(reuse, evidence)))
	testing.expect_value(t, inv_call(t, &h, INV_LIST, "list", reuse), good)

	// Reading the intact image again needs no restart.
	testing.expect(t, posix.rename(kept, image) == 0)
	again := inv_call(t, &h, INV_LIST, "list", inv_records(inv_load(&h, 2, three[:]), INV_SAMPLES))
	inv_has(t, again, {`"revision":2`})
}

@(test)
console_inventory_retirement_during_a_read_discards_the_load :: proc(t: ^testing.T) {
	h: Inv_Harness
	inv_init(t, &h, {"alpha", "beta", "delta"})
	defer inv_destroy(&h)
	inv_store(t, &h)
	three := INV_THREE
	evidence := inv_evidence(t, &h)
	h.console.terminal, h.console.read_ctx = inv_retiring_terminal, rawptr(&h.g)
	inv_refused(t, inv_call(t, &h, INV_OVERVIEW, "overview", inv_records(inv_load(&h, 1, three[:]), INV_SAMPLES, evidence)))
	testing.expect(t, h.g.st.retired && h.g.st.running == 0 && h.g.st.ticket == 0)
	testing.expect(t, !h.console.publication.published && !h.console.inventory.staged)
}

@(test)
console_inventory_allocation_failure_publishes_nothing :: proc(t: ^testing.T) {
	h: Inv_Harness
	inv_init(t, &h, {"alpha", "beta", "delta"})
	defer inv_destroy(&h)
	inv_store(t, &h)
	three := INV_THREE
	records := inv_records(inv_load(&h, 1, three[:]), INV_SAMPLES)
	// No memory at all, then memory for the frame and reply, so the load is staged first.
	for allowed, i in ([2]int{0, 2}) {
		principal := inv_admit(t, &h)
		testing.expect(t, sa.start(&h.g.st, 3, h.g.ordinal, gen_clock(&h.g)))
		parent: Inv_Parent
		worker: ^thread.Thread
		if i == 1 { worker = inv_parent_start(&h, &parent, "list", records) }
		budget := Inv_Budget{left = allowed, backing = context.temp_allocator}
		arena := mem.Allocator{procedure = inv_budget_alloc, data = &budget}
		_, err := console_resolve(rawptr(h.console), principal, .Query, CONSOLE_INSTANCES_FIELD, gql.v_obj(nil), arena)
		if worker != nil { inv_parent_join(t, &parent, worker) }
		testing.expect_value(t, err, gql.Resolver_Error.Failed)
		testing.expect_value(t, h.g.conn.session.read, rs.Read_State.Unavailable)
		inv_end(&h)
		testing.expect_value(t, h.console.requests, i)
		testing.expect(t, !h.console.publication.published && !h.console.inventory.staged)
	}
	inv_has(t, inv_call(t, &h, INV_LIST, "list", records), {`"revision":1`, `{"id":"delta",`})
}
