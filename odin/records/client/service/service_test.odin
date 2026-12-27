#+test
#+build darwin
package recordsservice

import client ".."
import owner "../../owner"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(private = "file", link_name = "realpath")
	c_realpath :: proc(path: cstring, resolved: [^]u8) -> cstring ---
}

// Every test runs a real owner over real files in a private 0700 directory
// under the isolated TMPDIR of the test run, with real local socket pairs.
// Fixtures are synthetic. No user store, credential or network is touched.

@(private = "file")
shared_p1 := [1]string{"p1"}

@(private = "file")
ALL :: client.Permissions{.Get, .List, .Query, .Set, .Delete, .Page}

// Channel 0 and 1 hold every grant and share p1. Channel 2 reads only.
@(private = "file")
table :: proc() -> [3]client.Binding {
	return {
		{workflow = "wf-a", shared = shared_p1[:], allowed = ALL},
		{workflow = "wf-b", shared = shared_p1[:], allowed = ALL},
		{workflow = "wf-ro", allowed = {.Get, .List, .Query}},
	}
}

@(private = "file")
Serve_Run :: struct {
	o:    ^owner.Owner,
	fds:  []posix.FD,
	cfg:  Config,
	exit: Exit,
}

@(private = "file")
serve_main :: proc(th: ^thread.Thread) {
	r := (^Serve_Run)(th.data)
	r.exit = serve(r.o, r.fds, r.cfg)
}

@(private = "file")
Rig :: struct {
	root:  string,
	o:     ^owner.Owner,
	n:     int,
	hosts: [3]posix.FD, // host ends of channels without a client
	ends:  [3]posix.FD, // service ends
	cl:    [3]^client.Client,
	stop:  Stop,
	run:   Serve_Run,
	th:    ^thread.Thread,
}

@(private = "file")
make_root :: proc(t: ^testing.T) -> string {
	base := posix.getenv("TMPDIR")
	testing.expect(t, base != nil && len(string(base)) > 0)
	buf: [512]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/records-service.XXXXXX", string(base)))
	if base == nil || n == 0 || posix.mkdtemp(raw_data(buf[:])) == nil {
		testing.fail_now(t, "cannot create the private test directory")
	}
	resolved: [1100]u8
	if c_realpath(cstring(raw_data(buf[:])), raw_data(resolved[:])) == nil {
		testing.fail_now(t, "cannot resolve the private test directory")
	}
	return strings.clone(string(cstring(raw_data(resolved[:]))), context.temp_allocator)
}

@(private = "file")
drop_root :: proc(root: string) {
	for name in ([]string{owner.DB_NAME, owner.LOCK_NAME, owner.JOURNAL_NAME, owner.WAL_NAME, owner.SHM_NAME}) {
		posix.unlink(strings.clone_to_cstring(fmt.tprintf("%s/%s", root, name), context.temp_allocator))
	}
	posix.rmdir(strings.clone_to_cstring(root, context.temp_allocator))
}

// trusted builds the owner table. declared is what each workflow process is
// told, and equals trusted unless a test needs a client that claims more.
@(private = "file")
make_rig :: proc(t: ^testing.T, trusted: []client.Binding, declared: []client.Binding = nil, with_clients := true) -> ^Rig {
	rig := new(Rig)
	rig.root = make_root(t)
	rig.n = len(trusted)
	for i in 0 ..< 3 {
		rig.hosts[i], rig.ends[i] = -1, -1
	}
	chans, ok := owner_channels(trusted, context.temp_allocator)
	testing.expect(t, ok)
	o, err := owner.open(rig.root, "principal-1", chans, owner.Config{create = true, wait_ms = 30})
	testing.expect_value(t, err, owner.Error.None)
	if err != .None {
		testing.fail_now(t, "owner did not open")
	}
	rig.o = o
	views := declared if declared != nil else trusted
	for i in 0 ..< rig.n {
		a, b, pst := client.pair()
		testing.expect_value(t, pst, client.Status.None)
		rig.ends[i] = b
		if with_clients {
			cl, cst := client.open(a, views[i], 3000)
			testing.expect_value(t, cst, client.Status.None)
			rig.cl[i] = cl
		} else {
			rig.hosts[i] = a
		}
	}
	return rig
}

@(private = "file")
launch :: proc(rig: ^Rig) {
	rig.run = Serve_Run {
		o   = rig.o,
		fds = rig.ends[:rig.n],
		cfg = Config{stop = &rig.stop},
	}
	rig.th = thread.create(serve_main)
	rig.th.data = &rig.run
	thread.start(rig.th)
}

@(private = "file")
join_serve :: proc(rig: ^Rig) -> Exit {
	if rig.th != nil {
		thread.join(rig.th)
		thread.destroy(rig.th)
		rig.th = nil
	}
	return rig.run.exit
}

// The owner is left open and usable after serve returns. Then it closes.
@(private = "file")
finish :: proc(t: ^testing.T, rig: ^Rig) {
	if rig.th != nil {
		request_stop(&rig.stop)
		join_serve(rig)
	}
	for i in 0 ..< 3 {
		client.close(rig.cl[i])
		if rig.hosts[i] >= 3 {
			posix.close(rig.hosts[i])
		}
	}
	res, err := owner.call(rig.o, owner.Request{channel = 0, op = .Head, key = "probe"})
	testing.expect_value(t, err, owner.Error.None)
	owner.destroy_result(&res)
	owner.close(rig.o)
	drop_root(rig.root)
	free(rig)
}

@(private = "file")
take_host :: proc(t: ^testing.T, rig: ^Rig, i: int) -> client.Link {
	l, st := client.link_open(rig.hosts[i])
	testing.expect_value(t, st, client.Status.None)
	rig.hosts[i] = -1
	return l
}

@(private = "file")
set :: proc(c: ^client.Client, key, value: string, expected: u64, scope := "") -> (client.Result, client.Status) {
	return client.call(c, client.Request{op = .Set, scope = scope, key = key, value = value, expected = expected})
}

@(private = "file")
del :: proc(c: ^client.Client, key: string, expected: u64, scope := "") -> (client.Result, client.Status) {
	return client.call(c, client.Request{op = .Delete, scope = scope, key = key, expected = expected})
}

@(private = "file")
get :: proc(c: ^client.Client, key: string, scope := "") -> (client.Result, client.Status) {
	return client.call(c, client.Request{op = .Get, scope = scope, key = key})
}

@(private = "file")
expect_set :: proc(t: ^testing.T, c: ^client.Client, key, value: string, expected, revision: u64, scope := "", loc := #caller_location) {
	res, st := set(c, key, value, expected, scope)
	testing.expect_value(t, st, client.Status.None, loc)
	testing.expect_value(t, res.revision, revision, loc)
	testing.expect(t, res.applied, "set was not applied", loc = loc)
	client.destroy_result(&res)
}

@(private = "file")
send_request :: proc(l: ^client.Link, id: u32, req: client.Request) -> client.Status {
	body := make([]u8, client.request_size(req), context.temp_allocator)
	client.encode_request(req, body)
	return client.write_frame(l, .Request, id, body, 2000)
}

// Read one reply frame. The transport status is None when a reply arrived.
@(private = "file")
read_reply :: proc(l: ^client.Link) -> (id: u32, status: client.Status, res: client.Result, transport: client.Status) {
	f, st := client.read_frame(l, {.Reply}, 3000)
	if st != .None {
		return 0, .None, {}, st
	}
	defer client.destroy_frame(&f)
	s, r, fail := client.decode_reply(f.body)
	if fail != .None {
		return f.id, .None, {}, fail
	}
	return f.id, s, r, .None
}

@(test)
two_channels_share_a_scope_and_isolate_workflows :: proc(t: ^testing.T) {
	tbl := table()
	rig := make_rig(t, tbl[:2])
	launch(rig)
	a, b := rig.cl[0], rig.cl[1]

	expect_set(t, a, "k", `{"v":1}`, 0, 1)
	// The other workflow does not see it and starts at zero.
	miss, st := get(b, "k")
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, miss.exists, false)
	client.destroy_result(&miss)
	expect_set(t, b, "k", `"b"`, 0, 1)

	// The shared scope is common, with one revision line.
	expect_set(t, a, "s", `{"n":1}`, 0, 1, "p1")
	seen, gst := get(b, "s", "p1")
	testing.expect_value(t, gst, client.Status.None)
	testing.expect_value(t, seen.entry.value, `{"n":1}`)
	testing.expect_value(t, seen.revision, u64(1))
	client.destroy_result(&seen)
	stale, sst := set(b, "s", `{"n":2}`, 0, "p1")
	testing.expect_value(t, sst, client.Status.Conflict)
	testing.expect_value(t, stale.revision, u64(1))
	testing.expect_value(t, stale.exists, true)
	client.destroy_result(&stale)
	expect_set(t, b, "s", `{"n":2}`, 1, 2, "p1")
	again, ast := get(a, "s", "p1")
	testing.expect_value(t, ast, client.Status.None)
	testing.expect_value(t, again.entry.value, `{"n":2}`)
	client.destroy_result(&again)

	// A scope that is not granted is denied by the client and never sent.
	_, dst := get(a, "k", "wf-b")
	testing.expect_value(t, dst, client.Status.Denied)

	finish(t, rig)
}

@(test)
list_query_and_delete_fence_cross_the_channel :: proc(t: ^testing.T) {
	tbl := table()
	rig := make_rig(t, tbl[:1])
	launch(rig)
	a := rig.cl[0]
	for key in ([]string{"a%1", "a%2", "a_3", "b"}) {
		expect_set(t, a, key, `{"v":1}`, 0, 1)
	}
	page, st := client.call(a, client.Request{op = .List, prefix = "a%", limit = 1, offset = 1})
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, len(page.entries), 1)
	if len(page.entries) == 1 {
		testing.expect_value(t, page.entries[0].key, "a%2")
		testing.expect_value(t, page.entries[0].value, `{"v":1}`)
	}
	testing.expect_value(t, page.more, false)
	client.destroy_result(&page)

	found, qst := client.call(a, client.Request{op = .Query, pattern = "v"})
	testing.expect_value(t, qst, client.Status.None)
	testing.expect_value(t, found.complete, true)
	testing.expect_value(t, len(found.entries), 4)
	client.destroy_result(&found)

	// Delete keeps its revision as the fence for recreation.
	gone, dst := del(a, "b", 1)
	testing.expect_value(t, dst, client.Status.None)
	testing.expect_value(t, gone.applied, true)
	testing.expect_value(t, gone.revision, u64(2))
	client.destroy_result(&gone)
	_, cst := set(a, "b", `{"v":2}`, 0)
	testing.expect_value(t, cst, client.Status.Conflict)
	_, cst = set(a, "b", `{"v":2}`, 1)
	testing.expect_value(t, cst, client.Status.Conflict)
	expect_set(t, a, "b", `{"v":2}`, 2, 3)

	finish(t, rig)
}

@(private = "file")
quoted :: proc(n: int) -> string {
	b := make([]u8, n, context.temp_allocator)
	for &c in b {
		c = 'a'
	}
	b[0], b[n - 1] = '"', '"'
	return string(b)
}

@(test)
large_values_cross_partial_reads_and_writes :: proc(t: ^testing.T) {
	tbl := table()
	rig := make_rig(t, tbl[:1])
	launch(rig)
	a := rig.cl[0]
	// Far above any socket buffer, so both sides read and write in pieces.
	value := quoted(900000)
	expect_set(t, a, "big", value, 0, 1)
	res, st := get(a, "big")
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, len(res.entry.value), 900000)
	testing.expect(t, res.entry.value == value)
	client.destroy_result(&res)
	finish(t, rig)
}

@(test)
owner_checks_the_grant_again :: proc(t: ^testing.T) {
	tbl := table()
	// The workflow process is told it may do everything and share p1. The
	// owner table decides, and channel 2 reads its own scope only.
	declared := [1]client.Binding{{workflow = "wf-ro", shared = shared_p1[:], allowed = ALL}}
	rig := make_rig(t, tbl[2:3], declared[:])
	launch(rig)
	c := rig.cl[0]
	_, st := set(c, "k", "1", 0)
	testing.expect_value(t, st, client.Status.Denied)
	_, st = get(c, "k", "p1")
	testing.expect_value(t, st, client.Status.Denied)
	_, st = client.call(c, client.Request{op = .Get, kind = .Internal, key = "noko/page-state/a"})
	testing.expect_value(t, st, client.Status.Denied)
	// A denial is a typed status and the channel stays usable.
	res, gst := get(c, "k")
	testing.expect_value(t, gst, client.Status.None)
	testing.expect_value(t, res.exists, false)
	client.destroy_result(&res)
	testing.expect(t, !client.broken(c))
	finish(t, rig)
}

@(test)
cancel_frame_that_is_already_waiting_wins_before_the_call :: proc(t: ^testing.T) {
	tbl := table()
	rig := make_rig(t, tbl[:1], with_clients = false)
	l := take_host(t, rig, 0)
	defer client.link_close(&l)
	// Both frames are in the socket before the pump starts.
	testing.expect_value(t, send_request(&l, 1, client.Request{op = .Set, key = "k", value = "1"}), client.Status.None)
	testing.expect_value(t, client.write_frame(&l, .Cancel, 1, nil, 1000), client.Status.None)
	launch(rig)
	id, status, res, transport := read_reply(&l)
	testing.expect_value(t, transport, client.Status.None)
	testing.expect_value(t, id, u32(1))
	testing.expect_value(t, status, client.Status.Cancelled)
	client.destroy_result(&res)
	// Nothing was written, and the channel is still in use.
	testing.expect_value(t, send_request(&l, 2, client.Request{op = .Head, key = "k"}), client.Status.None)
	id, status, res, transport = read_reply(&l)
	testing.expect_value(t, transport, client.Status.None)
	testing.expect_value(t, id, u32(2))
	testing.expect_value(t, status, client.Status.None)
	testing.expect_value(t, res.exists, false)
	client.destroy_result(&res)
	// A late cancel for the answered call is dropped, not fatal.
	testing.expect_value(t, client.write_frame(&l, .Cancel, 2, nil, 1000), client.Status.None)
	testing.expect_value(t, send_request(&l, 3, client.Request{op = .Head, key = "k"}), client.Status.None)
	id, status, res, transport = read_reply(&l)
	testing.expect_value(t, transport, client.Status.None)
	testing.expect_value(t, id, u32(3))
	client.destroy_result(&res)
	finish(t, rig)
}

@(private = "file")
expect_closed :: proc(t: ^testing.T, l: ^client.Link, loc := #caller_location) {
	_, _, _, transport := read_reply(l)
	testing.expect(t, transport == .Closed || transport == .Broken, "channel was not closed", loc = loc)
}

@(test)
protocol_violations_close_only_that_channel :: proc(t: ^testing.T) {
	tbl := table()
	rig := make_rig(t, tbl[:3], with_clients = false)
	bad := take_host(t, rig, 0)
	good := take_host(t, rig, 1)
	late := take_host(t, rig, 2)
	defer client.link_close(&bad)
	defer client.link_close(&good)
	defer client.link_close(&late)
	// Channel 0 sends garbage. Channel 2 sends two requests at once, which
	// breaks the one outstanding call rule, so the first is never run.
	junk := []u8{'X', 'X', 'X', 'X', 'X', 'X', 'X', 'X', 'X', 'X', 'X', 'X'}
	testing.expect_value(t, client.link_write(&bad, junk, 1000), client.Status.None)
	testing.expect_value(t, send_request(&late, 1, client.Request{op = .Set, key = "twice", value = "1"}), client.Status.None)
	testing.expect_value(t, send_request(&late, 2, client.Request{op = .Set, key = "twice", value = "2"}), client.Status.None)
	launch(rig)
	expect_closed(t, &bad)
	expect_closed(t, &late)
	// Channel 1 is unaffected and reuses no state of the others.
	testing.expect_value(t, send_request(&good, 1, client.Request{op = .Head, key = "twice"}), client.Status.None)
	id, status, res, transport := read_reply(&good)
	testing.expect_value(t, transport, client.Status.None)
	testing.expect_value(t, id, u32(1))
	testing.expect_value(t, status, client.Status.None)
	testing.expect_value(t, res.exists, false)
	client.destroy_result(&res)
	// The pipelined first request did not write anything.
	probe, perr := owner.call(rig.o, owner.Request{channel = 2, op = .Head, key = "twice"})
	testing.expect_value(t, perr, owner.Error.None)
	testing.expect_value(t, probe.exists, false)
	owner.destroy_result(&probe)
	// The same id twice closes the channel.
	testing.expect_value(t, send_request(&good, 2, client.Request{op = .Head, key = "twice"}), client.Status.None)
	_, _, r2, t2 := read_reply(&good)
	testing.expect_value(t, t2, client.Status.None)
	client.destroy_result(&r2)
	testing.expect_value(t, send_request(&good, 2, client.Request{op = .Head, key = "twice"}), client.Status.None)
	expect_closed(t, &good)
	finish(t, rig)
}

@(test)
oversize_and_malformed_frames_are_closed_without_running :: proc(t: ^testing.T) {
	tbl := table()
	rig := make_rig(t, tbl[:2], with_clients = false)
	big := take_host(t, rig, 0)
	bad := take_host(t, rig, 1)
	defer client.link_close(&big)
	defer client.link_close(&bad)
	head: [client.HEADER_SIZE]u8
	client.encode_header(head[:], .Request, 1, 0)
	// A length above the request cap, with no body behind it.
	head[8], head[9], head[10], head[11] = 0x7f, 0xff, 0xff, 0xff
	testing.expect_value(t, client.link_write(&big, head[:], 1000), client.Status.None)
	// A well framed body that is not a request.
	testing.expect_value(t, client.write_frame(&bad, .Request, 1, []u8{0xff, 0xff}, 1000), client.Status.None)
	launch(rig)
	expect_closed(t, &big)
	expect_closed(t, &bad)
	finish(t, rig)
}

@(private = "file")
Racer :: struct {
	c:        ^client.Client,
	key:      string,
	status:   client.Status,
	revision: u64,
	applied:  bool,
}

@(private = "file")
racer_main :: proc(th: ^thread.Thread) {
	r := (^Racer)(th.data)
	res, st := client.call(r.c, client.Request{op = .Set, scope = "p1", key = r.key, value = `"b"`, expected = 0})
	r.status, r.revision, r.applied = st, res.revision, res.applied
	client.destroy_result(&res)
}

@(test)
two_channels_race_one_parent_with_one_winner :: proc(t: ^testing.T) {
	tbl := table()
	rig := make_rig(t, tbl[:2])
	launch(rig)
	for i in 0 ..< 20 {
		key := fmt.tprintf("race-%d", i)
		racer := Racer {
			c   = rig.cl[1],
			key = key,
		}
		th := thread.create(racer_main)
		th.data = &racer
		thread.start(th)
		res, st := set(rig.cl[0], key, `"a"`, 0, "p1")
		mine_applied, mine_status, mine_rev := res.applied, st, res.revision
		client.destroy_result(&res)
		thread.join(th)
		thread.destroy(th)
		wins := int(mine_applied) + int(racer.applied)
		testing.expectf(t, wins == 1, "round %d had %d winners", i, wins)
		loser := racer.status if mine_applied else mine_status
		testing.expectf(t, loser == .Conflict, "round %d loser got %v", i, loser)
		testing.expect_value(t, mine_rev, u64(1))
		testing.expect_value(t, racer.revision, u64(1))
	}
	finish(t, rig)
}

@(test)
stop_flag_ends_serve_and_closes_every_endpoint :: proc(t: ^testing.T) {
	tbl := table()
	rig := make_rig(t, tbl[:2])
	launch(rig)
	expect_set(t, rig.cl[0], "k", "1", 0, 1)
	request_stop(&rig.stop)
	testing.expect_value(t, join_serve(rig), Exit.Stopped)
	for i in 0 ..< 2 {
		testing.expect(t, posix.fcntl(rig.ends[i], .GETFD) < 0, "service end stayed open")
		_, st := get(rig.cl[i], "k")
		testing.expect(t, st == .Closed || st == .Broken, "client did not see the close")
		testing.expect(t, client.broken(rig.cl[i]))
	}
	// The owner is still open, and the acknowledged change is there.
	res, err := owner.call(rig.o, owner.Request{channel = 0, op = .Get, key = "k"})
	testing.expect_value(t, err, owner.Error.None)
	testing.expect_value(t, res.revision, u64(1))
	owner.destroy_result(&res)
	finish(t, rig)
}

@(test)
serve_returns_when_every_client_closes :: proc(t: ^testing.T) {
	tbl := table()
	rig := make_rig(t, tbl[:2])
	launch(rig)
	expect_set(t, rig.cl[1], "k", "1", 0, 1)
	client.close(rig.cl[0])
	rig.cl[0] = nil
	client.close(rig.cl[1])
	rig.cl[1] = nil
	testing.expect_value(t, join_serve(rig), Exit.Drained)
	finish(t, rig)
}

@(test)
serve_notifies_only_after_adopting_every_endpoint :: proc(t: ^testing.T) {
	Ready_Check :: struct {
		rig:     ^Rig,
		want:    Exit,
		calls:   int,
	}
	notify :: proc(data: rawptr) -> bool {
		check := cast(^Ready_Check)data
		check.calls += 1
		if check.want == .Failed {
			return false
		}
		for &fd in check.rig.hosts {
			posix.close(fd)
			fd = -1
		}
		if check.want == .Stopped {
			request_stop(&check.rig.stop)
		}
		return true
	}
	tbl := table()
	for tc in ([?]struct{want: Exit, disconnect: bool, calls: int}{
		{.Drained, false, 1},
		{.Stopped, false, 1},
		{.Failed, false, 1},
		{.Failed, true, 0},
	}) {
		rig := make_rig(t, tbl[:], with_clients = false)
		if tc.disconnect {
			posix.close(rig.hosts[2])
			rig.hosts[2] = -1
		}
		if tc.want == .Failed {
			// Startup failures take precedence even when stop is already set.
			request_stop(&rig.stop)
		}
		check := Ready_Check{rig = rig, want = tc.want}
		ends := rig.ends
		rig.ends = {-1, -1, -1}
		exit := serve(rig.o, ends[:], Config{stop = &rig.stop, ready = notify, ready_data = &check})
		testing.expect_value(t, exit, tc.want)
		testing.expect_value(t, check.calls, tc.calls)
		for fd in ends {
			testing.expect(t, posix.fcntl(fd, .GETFD) < 0, "service end stayed open")
		}
		finish(t, rig)
	}
}

@(test)
bad_arguments_close_every_descriptor :: proc(t: ^testing.T) {
	tbl := table()
	rig := make_rig(t, tbl[:1], with_clients = false)
	devnull := posix.open("/dev/null", {.RDWR})
	testing.expect(t, devnull >= 3)
	// A good socket and a descriptor that is not a socket.
	ends := [2]posix.FD{rig.ends[0], devnull}
	testing.expect_value(t, serve(rig.o, ends[:], Config{}), Exit.Failed)
	testing.expect(t, posix.fcntl(ends[0], .GETFD) < 0)
	testing.expect(t, posix.fcntl(ends[1], .GETFD) < 0)
	rig.ends[0] = -1
	// No owner at all.
	a, b, st := client.pair()
	testing.expect_value(t, st, client.Status.None)
	one := [1]posix.FD{b}
	testing.expect_value(t, serve(nil, one[:], Config{}), Exit.Failed)
	testing.expect(t, posix.fcntl(b, .GETFD) < 0)
	posix.close(a)
	// Nothing to serve.
	testing.expect_value(t, serve(rig.o, nil, Config{}), Exit.Failed)
	finish(t, rig)
}

@(test)
statuses_permissions_and_operations_map_one_to_one :: proc(t: ^testing.T) {
	for e in owner.Error {
		testing.expectf(t, u8(status_of(e)) == u8(e), "status %v moved", e)
	}
	for p in client.Permission {
		got := permissions_of({p})
		want := owner.Permissions{owner.Permission(u8(p))}
		testing.expectf(t, got == want, "permission %v moved", p)
	}
	for op in client.Op {
		testing.expectf(t, u8(op_of(op)) == u8(op), "operation %v moved", op)
	}
	testing.expect_value(t, permissions_of({}), owner.Permissions{})
	testing.expect_value(t, permissions_of(ALL), owner.Permissions{.Get, .List, .Query, .Set, .Delete, .Page})
}
