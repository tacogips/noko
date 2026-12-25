#+test
#+build darwin
package main

// Native tests of the console variant. They drive the real gates, controller
// and private pipes with a fixed clock and a counting store read. A second
// thread plays the trusted parent for inventory replies.

import "core:c"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import ch "../../consolehost"
import cv "../../consoleview"
import rs "../../runtimesession"
import sa "../../servingadmission"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

foreign import console_test_libc "system:c"

@(default_calling_convention = "c", private = "file")
foreign console_test_libc {
	@(link_name = "pipe")
	console_test_pipe :: proc(fds: ^[2]c.int) -> c.int ---
	@(link_name = "close")
	console_test_close :: proc(fd: c.int) -> c.int ---
}

@(private = "file")
BEARER :: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
@(private = "file")
CHAIN :: "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
@(private = "file")
AUTHORITY :: "127.0.0.1:4242"
@(private = "file")
STORE_SENTINEL :: "/private/path/secret-value"

@(private = "file")
GRANT :: "noko-console-grant-v1\nscope\tconsole-read\nprofile\tlocal\ngeneration\t3\nrun\t7\nbearer\t" + BEARER +
	"\ninventory\t1\nrevision\t0\ninstance\tone\tw\tsrc\tdirectory\t0\t1\tOne\nenv\tZED\nenv\tTOKEN\nrequired\tTOKEN\nrequired\tOTHER\n"

@(private = "file")
LIST :: `{"query":"{ consoleInstances { profile revision items { id workflowId sourceId sourceKind isDefault enabledAtLaunch name status statusDetail active generation admissionOpen running queued environmentVariables { name isSet masked } requiredEnvironment { name present } } } }"}`
@(private = "file")
FOUND :: `{"query":"{ consoleInstance(identity: \"one\") { profile revision item { id running } } }"}`
@(private = "file")
MISSING :: `{"query":"{ consoleInstance(identity: \"/private/path\") { profile revision item { id } } }"}`
@(private = "file")
OVERVIEW :: `{"query":"{ opsOverview { profile revision instances { id status } workflows { sourceId name workflowId scope sourceKind entryStepId managerStepId stepsTruncated steps { id nodeId role transitions { toStepId label fanoutJoinStepId } } nodes { id kind role addon } } workflowsTruncated runs { instanceId sessionId workflowId status currentStepId activeStepIds updatedAt } runsTruncated } }"}`

@(private = "file")
Console_Harness :: struct {
	g:           Gen_Serve,
	console:     ^Console_Host,
	ctl:         [2]c.int,
	out:         [2]c.int,
	inv:         [2]c.int,
	receipt:     Console_Receipt,
	read_ok:     bool,
	store_reads: int,
}

@(private = "file")
console_fake_read :: proc(ctx: rawptr, root: string, id: u64) -> (Console_Receipt, bool) {
	h := cast(^Console_Harness)ctx
	h.store_reads += 1
	return h.receipt, h.read_ok
}

@(private = "file")
console_harness_init :: proc(t: ^testing.T, h: ^Console_Harness, inventory := true) {
	testing.expect_value(t, console_test_pipe(&h.ctl), 0)
	testing.expect_value(t, console_test_pipe(&h.out), 0)
	testing.expect_value(t, console_test_pipe(&h.inv), 0)
	h.receipt = {revision = 4}
	for i in 0 ..< len(h.receipt.chain) { h.receipt.chain[i] = 'c' }
	h.read_ok = true
	state, state_ok := sa.init(3)
	testing.expect(t, state_ok)
	h.g.st = state
	h.g.generation, h.g.root, h.g.run_id = 3, STORE_SENTINEL, 7
	h.g.in_fd, h.g.out_fd = h.ctl[0], h.out[1]
	h.g.fixed_clock, h.g.clock = true, 1000
	h.g.authority_len = catalog_serve_authority(h.g.authority[:], 4242)
	h.console = new(Console_Host)
	h.console.g, h.console.profile = &h.g, "local"
	h.console.read, h.console.read_ctx = console_fake_read, rawptr(h)
	n := copy(h.console.frame[:], GRANT)
	testing.expect(t, ch.launch_decode(string(h.console.frame[:n]), &h.console.launch))
	h.console.launch.inventory = inventory
	h.console.channel = {fd = h.inv[0]}
	copy(h.g.token[:], h.console.launch.bearer)
	testing.expect(t, console_publish(h.console))
	h.g.console, h.g.executor = rawptr(h.console), console_execute
}

@(private = "file")
console_harness_destroy :: proc(h: ^Console_Harness) {
	for fd in ([6]c.int{h.ctl[0], h.ctl[1], h.out[0], h.out[1], h.inv[0], h.inv[1]}) {
		if fd > 2 { _ = console_test_close(fd) }
	}
	free(h.console)
}

@(private = "file")
console_write :: proc(fd: c.int, text: string) {
	_ = gen_write_fd(fd, raw_data(text), uint(len(text)))
}

// Queue one call the way the transport does, up to the body.
@(private = "file")
console_admit :: proc(h: ^Console_Harness, bearer: string = BEARER, generation: string = "3") -> (rawptr, bool) {
	h.g.calls += 1
	h.g.ordinal = u64(h.g.calls)
	h.g.call_started = gen_clock(&h.g)
	ready := runtime_server_init(&h.g.conn, STORE_SENTINEL, 7, gen_read, rawptr(&h.g)) &&
		rs.rs_prepare(&h.g.conn.session, true) && rs.rs_bind(&h.g.conn.session, true) && rs.rs_begin(&h.g.conn.session)
	if !ready { return nil, false }
	headers := [3]transport.Header{
		{"Host", AUTHORITY},
		{"Authorization", strings.concatenate({"Bearer ", bearer}, context.temp_allocator)},
		{"X-Noko-Generation", generation},
	}
	return gen_identify(rawptr(&h.g), headers[:], context.temp_allocator)
}

@(private = "file")
console_end :: proc(h: ^Console_Harness) {
	gen_call_end(&h.g, .None)
	gen_conn_release(&h.g)
}

@(private = "file")
console_run :: proc(h: ^Console_Harness, principal: rawptr, body: string) -> string {
	response, err := console_execute(rawptr(&h.g), principal, transmute([]u8)body, runtime_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "" }
	return strings.clone(string(response.body), context.temp_allocator)
}

@(private = "file")
console_call :: proc(t: ^testing.T, h: ^Console_Harness, body: string) -> string {
	principal, ok := console_admit(h)
	testing.expect(t, ok)
	text := console_run(h, principal, body)
	console_end(h)
	return text
}

// The parent: wait for the request line, then send one frame or control text.
@(private = "file")
Parent :: struct {
	out_fd, write_fd: c.int,
	line, bytes:      string,
	framed, saw:      bool,
}

@(private = "file")
parent_main :: proc(t: ^thread.Thread) {
	p := cast(^Parent)t.data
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
	if p.framed {
		head := [4]u8{0, 0, u8(len(p.bytes) >> 8), u8(len(p.bytes))}
		_ = gen_write_fd(p.write_fd, &head[0], 4)
	}
	console_write(p.write_fd, p.bytes)
}

@(private = "file")
console_reply :: proc(ordinal: int, status: string, cause: string = "", active: string = "active\tstart\n") -> string {
	builder := strings.builder_make(context.temp_allocator)
	strings.write_string(&builder, "noko-console-inventory-v1\nrequest\tlocal\t0\t3\t")
	strings.write_int(&builder, ordinal)
	strings.write_string(&builder, "\t7\nbinding\tone\tw\tsrc\n")
	if status != "" {
		strings.write_string(&builder, "receipt\t4\t" + CHAIN + "\t")
		strings.write_string(&builder, cause)
		strings.write_string(&builder, "\noperations\trun\n")
	} else {
		strings.write_string(&builder, "operations\tnone\n")
	}
	strings.write_string(&builder, "workflow\tsrc\tFlow\tw\tlocal\tdirectory\tstart\t\t0\nstep\tstart\tseed\tworker\ntransition\tstart\tstart\tagain\t\nnode\tseed\tliteral\t\t\n")
	if status != "" {
		strings.write_string(&builder, "run\tone\tw\t")
		strings.write_string(&builder, status)
		strings.write_string(&builder, "\t\t2026-12-01T00:00:00Z\n")
		strings.write_string(&builder, active)
	}
	strings.write_string(&builder, "runs_truncated\t0\nworkflows_truncated\t0\n")
	return strings.to_string(builder)
}

// One overview call while the parent answers bytes on fd.
@(private = "file")
console_overview :: proc(t: ^testing.T, h: ^Console_Harness, fd: c.int, bytes: string, framed := true) -> string {
	principal, ok := console_admit(h)
	testing.expect(t, ok)
	line := strings.builder_make(context.temp_allocator)
	strings.write_string(&line, "INVENTORY 3 ")
	strings.write_int(&line, h.g.calls)
	strings.write_string(&line, "\n")
	parent := Parent{out_fd = h.out[0], write_fd = fd, line = strings.to_string(line), bytes = bytes, framed = framed}
	worker := thread.create(parent_main)
	worker.data = &parent
	thread.start(worker)
	text := console_run(h, principal, OVERVIEW)
	thread.join(worker)
	thread.destroy(worker)
	testing.expect(t, parent.saw)
	console_end(h)
	return text
}

@(private = "file")
no_data :: proc(t: ^testing.T, text: string, loc := #caller_location) {
	testing.expect(t, strings.contains(text, `"data":null`) && strings.contains(text, `"RESOLVER"`), text, loc = loc)
}

@(private = "file")
no_sentinel :: proc(t: ^testing.T, text: string, loc := #caller_location) {
	for sentinel in ([]string{"secret-value", "/private/path", BEARER, CHAIN}) {
		testing.expect(t, !strings.contains(text, sentinel), "a private value reached a response", loc = loc)
	}
}

@(test)
console_parse_accepts_only_the_appended_profile :: proc(t: ^testing.T) {
	opts, profile, ok := console_serve_parse([]string{"--generation", "3", "--runtime", "7", "--store", "/abs/root", "--console", "local"})
	testing.expect(t, ok)
	testing.expect_value(t, opts.generation, u64(3))
	testing.expect_value(t, profile, "local")
	bad := [][]string{
		{"--generation", "3", "--runtime", "7", "--store", "/abs/root"},
		{"--generation", "3", "--runtime", "7", "--store", "/abs/root", "--console"},
		{"--generation", "3", "--runtime", "7", "--store", "/abs/root", "--console", ""},
		{"--generation", "3", "--runtime", "7", "--store", "/abs/root", "--console", "a b"},
		{"--generation", "3", "--runtime", "7", "--store", "/abs/root", "--console", "--once"},
		{"--generation", "3", "--runtime", "7", "--store", "/abs/root", "--once", "local"},
		{"--generation", "0", "--runtime", "7", "--store", "/abs/root", "--console", "local"},
		{"--generation", "3", "--runtime", "7", "--store", "relative", "--console", "local"},
		{"--console", "local", "--generation", "3", "--runtime", "7", "--store", "/abs/root"},
	}
	for tail in bad {
		_, _, accepted := console_serve_parse(tail)
		testing.expectf(t, !accepted, "accepted %v", tail)
	}
}

@(test)
console_boot_needs_an_exact_scoped_grant_frame :: proc(t: ^testing.T) {
	boot :: proc(t: ^testing.T, profile: string, generation: u64, bytes: string, framed: bool) -> (bool, int) {
		g: Gen_Serve
		ctl: [2]c.int
		testing.expect_value(t, console_test_pipe(&ctl), 0)
		defer {
			_ = console_test_close(ctl[0])
		}
		g.in_fd, g.generation, g.run_id = ctl[0], generation, 7
		g.fixed_clock = true
		console := new(Console_Host)
		defer free(console)
		console.g, console.profile = &g, profile
		if framed {
			head := [4]u8{0, 0, u8(len(bytes) >> 8), u8(len(bytes))}
			_ = gen_write_fd(ctl[1], &head[0], 4)
		}
		console_write(ctl[1], bytes)
		console_write(ctl[1], "OPEN 3 1\n")
		_ = console_test_close(ctl[1])
		ok := console_boot(console)
		rest: [64]u8
		return ok, gen_read_fd(ctl[0], &rest[0], len(rest))
	}
	ok, rest := boot(t, "local", 3, GRANT, true)
	testing.expect(t, ok)
	testing.expect_value(t, rest, len("OPEN 3 1\n"))
	ok, _ = boot(t, "other", 3, GRANT, true)
	testing.expect(t, !ok)
	ok, _ = boot(t, "local", 4, GRANT, true)
	testing.expect(t, !ok)
	ok, _ = boot(t, "local", 3, BEARER + "\n", false)
	testing.expect(t, !ok)
}

@(test)
console_instance_queries_project_the_actual_slot_and_masked_metadata :: proc(t: ^testing.T) {
	h: Console_Harness
	console_harness_init(t, &h)
	defer console_harness_destroy(&h)
	text := console_call(t, &h, LIST)
	want := `{"data":{"consoleInstances":{"profile":"local","revision":0,"items":[{"id":"one","workflowId":"w","sourceId":"src","sourceKind":"directory","isDefault":false,"enabledAtLaunch":true,"name":"One","status":"running","statusDetail":"admission open","active":true,"generation":"3","admissionOpen":true,"running":1,"queued":0,"environmentVariables":[{"name":"TOKEN","isSet":true,"masked":"********"},{"name":"ZED","isSet":true,"masked":"********"}],"requiredEnvironment":[{"name":"TOKEN","present":true},{"name":"OTHER","present":null}]}]}}}`
	testing.expect_value(t, text, want)
	testing.expect_value(t, console_call(t, &h, FOUND), `{"data":{"consoleInstance":{"profile":"local","revision":0,"item":{"id":"one","running":1}}}}`)
	missing := console_call(t, &h, MISSING)
	testing.expect_value(t, missing, `{"data":{"consoleInstance":{"profile":"local","revision":0,"item":null}}}`)
	no_sentinel(t, text)
	testing.expect_value(t, h.store_reads, 0)
	testing.expect_value(t, h.console.requests, 0)
	testing.expect_value(t, h.g.reads, 3)
}

@(test)
console_samples_follow_queue_close_expiry_and_retirement :: proc(t: ^testing.T) {
	h: Console_Harness
	console_harness_init(t, &h)
	defer console_harness_destroy(&h)
	_, ok := console_admit(&h)
	testing.expect(t, ok)
	queued, _ := cv.observe(ch.sample(&h.g.st, h.console.controller, gen_clock(&h.g)))
	testing.expect(t, queued.active && queued.queued == 1 && queued.running == 0)
	testing.expect(t, sa.start(&h.g.st, 3, h.g.ordinal, gen_clock(&h.g)))
	console_write(h.ctl[1], "CLOSE 3 5 10\n")
	grant, granted := console_take(h.console)
	testing.expect(t, granted)
	closed, _ := cv.observe(grant.sample)
	testing.expect(t, closed.running == 1 && closed.queued == 0 && !closed.admission_open && closed.detail == "admission closed")
	testing.expect(t, console_release(h.console, grant.ticket))
	// A higher publication revision after the grant supersedes the sample.
	published := h.console.publication
	next := published.value
	next.revision += 1
	testing.expect_value(t, cv.publish(&h.console.publication, next, "local"), cv.Publish_Result.Ok)
	testing.expect(t, !console_release(h.console, grant.ticket))
	h.console.publication = published
	_, again := console_take(h.console)
	testing.expect(t, !again)
	h.g.clock += 11 * sa.NS_PER_SECOND
	expired, _ := cv.observe(ch.sample(&h.g.st, h.console.controller, gen_clock(&h.g)))
	testing.expect(t, expired.admission_open)
	console_write(h.ctl[1], "RETIRE 3\n")
	testing.expect(t, !console_release(h.console, grant.ticket))
	stopped, _ := cv.observe(ch.sample(&h.g.st, h.console.controller, gen_clock(&h.g)))
	testing.expect(t, !stopped.active && stopped.status == "stopped" && stopped.running == 0)
	// A successor owns the identity. A late retire of the old one changes nothing.
	testing.expect(t, cv.detach(&h.console.controller, 3) && cv.attach(&h.console.controller, 4))
	testing.expect(t, !cv.detach(&h.console.controller, 3) && h.console.controller.attached)
	testing.expect(t, !console_release(h.console, grant.ticket))
	console_end(&h)
}

@(test)
console_denial_happens_before_any_read_or_request :: proc(t: ^testing.T) {
	h: Console_Harness
	console_harness_init(t, &h)
	defer console_harness_destroy(&h)
	// The ordinary reader bearer and a foreign generation are never queued.
	_, ok := console_admit(&h, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
	testing.expect(t, !ok && h.g.st.queued == 0)
	_, ok = console_admit(&h, BEARER, "4")
	testing.expect(t, !ok && h.g.st.queued == 0)
	documents := []string{
		`{"query":"{ sessionStatus { sessionId } }"}`,
		`{"query":"mutation { consoleInstances { profile } }"}`,
		`{"query":"{ a: opsOverview { profile } }"}`,
		`{"query":"{ consoleInstances { profile } opsOverview { profile } }"}`,
		`{"query":"{ opsOverview(snapshot: \"secret-value\") { profile } }"}`,
		`{"query":"{ consoleInstance { profile } }"}`,
	}
	for body in documents {
		text := console_call(t, &h, body)
		testing.expect(t, strings.contains(text, `"errors"`) && !strings.contains(text, `"local"`), text)
		no_sentinel(t, text)
	}
	foreign_principal: u8
	_, admitted := console_admit(&h)
	testing.expect(t, admitted)
	text := console_run(&h, rawptr(&foreign_principal), OVERVIEW)
	testing.expect(t, strings.contains(text, `"UNAUTHENTICATED"`))
	console_end(&h)
	// A grant that no longer matches denies with the right principal too.
	h.console.launch.grant.scope = "session-read"
	text = console_call(t, &h, OVERVIEW)
	testing.expect(t, strings.contains(text, `"errors"`) && !strings.contains(text, `"local"`))
	testing.expect_value(t, h.store_reads, 0)
	testing.expect_value(t, h.console.requests, 0)
	testing.expect_value(t, h.g.reads, 0)
}

@(test)
console_overview_is_fresh_and_correlated_on_every_call :: proc(t: ^testing.T) {
	h: Console_Harness
	console_harness_init(t, &h)
	defer console_harness_destroy(&h)
	first := console_overview(t, &h, h.inv[1], console_reply(1, ""))
	testing.expect(t, strings.contains(first, `"runs":[],"runsTruncated":false`), first)
	second := console_overview(t, &h, h.inv[1], console_reply(2, "running"))
	for part in ([]string{
		`"revision":0`,
		`"steps":[{"id":"start","nodeId":"seed","role":"worker","transitions":[{"toStepId":"start","label":"again","fanoutJoinStepId":null}]}]`,
		`"nodes":[{"id":"seed","kind":"literal","role":null,"addon":null}]`,
		`"managerStepId":null`,
		`"runs":[{"instanceId":"one","sessionId":"7","workflowId":"w","status":"running","currentStepId":null,"activeStepIds":["start"],"updatedAt":"2026-12-01T00:00:00Z"}]`,
	}) {
		testing.expect(t, strings.contains(second, part), second)
	}
	no_sentinel(t, second)
	h.receipt.cause = "succeeded"
	third := console_overview(t, &h, h.inv[1], console_reply(3, "succeeded", "succeeded", ""))
	testing.expect(t, strings.contains(third, `"status":"succeeded"`) && strings.contains(third, `"activeStepIds":[]`), third)
	testing.expect_value(t, h.store_reads, 3)
	testing.expect_value(t, h.console.requests, 3)
	// An earlier ordinal at the same revision is refused and fences the pipe.
	replayed := console_overview(t, &h, h.inv[1], console_reply(3, "succeeded", "succeeded", ""))
	no_data(t, replayed)
	testing.expect(t, h.console.channel.fenced)
	fenced := console_call(t, &h, OVERVIEW)
	no_data(t, fenced)
	testing.expect_value(t, h.console.requests, 4)
	testing.expect_value(t, h.store_reads, 4)
	// Instance views stay independent of the inventory.
	testing.expect(t, strings.contains(console_call(t, &h, LIST), `"running":1`))
}

@(test)
console_overview_refuses_absent_failed_and_contradictory_inventory :: proc(t: ^testing.T) {
	absent: Console_Harness
	console_harness_init(t, &absent, false)
	defer console_harness_destroy(&absent)
	no_data(t, console_call(t, &absent, OVERVIEW))
	testing.expect_value(t, absent.store_reads, 0)
	testing.expect_value(t, absent.console.requests, 0)

	unread: Console_Harness
	console_harness_init(t, &unread)
	defer console_harness_destroy(&unread)
	unread.read_ok = false
	no_data(t, console_call(t, &unread, OVERVIEW))
	testing.expect_value(t, unread.console.requests, 0)

	faults := []string{
		console_reply(1, "running", "failed"),
		console_reply(1, "succeeded", "", ""),
		"noko-console-inventory-v1\nsecret-value /private/path\n",
	}
	for fault in faults {
		h: Console_Harness
		console_harness_init(t, &h)
		text := console_overview(t, &h, h.inv[1], fault)
		no_data(t, text)
		no_sentinel(t, text)
		testing.expect(t, h.console.channel.fenced)
		console_harness_destroy(&h)
	}
}

@(test)
console_retirement_during_inventory_discards_the_result :: proc(t: ^testing.T) {
	h: Console_Harness
	console_harness_init(t, &h)
	defer console_harness_destroy(&h)
	// The parent answers the request with a retirement instead of a reply.
	text := console_overview(t, &h, h.ctl[1], "RETIRE 3\n", false)
	no_data(t, text)
	testing.expect(t, h.g.st.retired && h.g.st.running == 0 && h.g.st.ticket == 0)
}

@(private = "file")
console_no_memory :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
console_allocation_failure_releases_no_partial_result :: proc(t: ^testing.T) {
	h: Console_Harness
	console_harness_init(t, &h)
	defer console_harness_destroy(&h)
	principal, ok := console_admit(&h)
	testing.expect(t, ok)
	testing.expect(t, sa.start(&h.g.st, 3, h.g.ordinal, gen_clock(&h.g)))
	arena := mem.Allocator{procedure = console_no_memory}
	_, err := console_resolve(rawptr(h.console), principal, .Query, CONSOLE_INSTANCES_FIELD, gql.v_obj(nil), arena)
	testing.expect_value(t, err, gql.Resolver_Error.Failed)
	testing.expect_value(t, h.g.conn.session.read, rs.Read_State.Unavailable)
	sync.mutex_lock(&h.g.mu)
	testing.expect(t, sa.invariant(&h.g.st))
	sync.mutex_unlock(&h.g.mu)
	console_end(&h)
	testing.expect(t, h.g.st.running == 0 && h.g.st.ticket == 0)
}
