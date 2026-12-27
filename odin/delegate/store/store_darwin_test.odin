#+test
package delegatestore

import delegate "../"
import tp "../../topics"
import ts "../../topics/store"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(private)
Fixture :: struct {
	path: string,
	fd:   i32,
}

@(private)
fixture :: proc(t: ^testing.T) -> (f: Fixture) {
	made, err := os.make_directory_temp("", "delegate-store-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(made)
	buf: [posix.PATH_MAX]u8
	name := strings.clone_to_cstring(made, context.temp_allocator)
	real := posix.realpath(name, raw_data(buf[:]))
	f.path = strings.clone(string(real), context.allocator)
	cpath := strings.clone_to_cstring(f.path, context.temp_allocator)
	f.fd = i32(posix.open(cpath, {.DIRECTORY, .CLOEXEC, .NOFOLLOW}))
	testing.expect(t, f.fd >= 0)
	return
}

@(private)
done :: proc(f: ^Fixture) {
	_ = posix.close(posix.FD(f.fd))
	_ = os.remove_all(f.path)
	delete(f.path)
}

// The names in the folder, sorted by the reader.
@(private)
names :: proc(f: ^Fixture) -> int {
	handle, err := os.open(f.path)
	if err != nil {return -1}
	defer os.close(handle)
	entries, _ := os.read_dir(handle, -1, context.temp_allocator)
	return len(entries)
}

@(private)
sample :: proc(id, dir: string, level: int = 3) -> Record {
	r := Record{id = id, topic = "topic:general", working_dir = dir, model = "m", agent = .Claude_Code, started_ms = 1000, deadline_ms = 1000}
	r.access = {.Danger_Full_Access, .Default}
	if level == 1 {r.access = {.Read_Only, .Stated}}
	return r
}

@(test)
test_read_creates_nothing :: proc(t: ^testing.T) {
	f := fixture(t)
	defer done(&f)
	_, status := open(f.fd, f.path, .Read)
	testing.expect_value(t, status, Status.Absent)
	_, status = open(f.fd, f.path, .Write)
	testing.expect_value(t, status, Status.Absent)
	testing.expect_value(t, names(&f), 0)
	s, created := open(f.fd, f.path, .Create)
	testing.expect_value(t, created, Status.Ok)
	close(&s)
	again, reopened := open(f.fd, f.path, .Read)
	testing.expect_value(t, reopened, Status.Ok)
	close(&again)
}

@(test)
test_one_claim_out_of_two :: proc(t: ^testing.T) {
	f := fixture(t)
	defer done(&f)
	s, _ := open(f.fd, f.path, .Create)
	defer close(&s)
	_, inserted := insert(&s, sample("a", "/w"), {"do", "/x", "/h"}, .Queued)
	testing.expect_value(t, inserted, Status.Ok)
	oldest, found := oldest_queued(&s)
	testing.expect_value(t, found, Status.Ok)
	testing.expect_value(t, oldest, "a")
	other, second := open(f.fd, f.path, .Write)
	testing.expect_value(t, second, Status.Ok)
	defer close(&other)
	r, l, first := claim(&s, "a", 5)
	testing.expect_value(t, first, Status.Ok)
	testing.expect_value(t, r.state, delegate.State.Starting)
	testing.expect_value(t, l.text, "do")
	testing.expect_value(t, l.executable, "/x")
	_, _, refused := claim(&other, "a", 6)
	testing.expect_value(t, refused, Status.Stale)
	check_topic_start_fences(t, &s, f)
}

@(test)
test_settle_once_and_not_from_queued :: proc(t: ^testing.T) {
	f := fixture(t)
	defer done(&f)
	s, _ := open(f.fd, f.path, .Create)
	defer close(&s)
	_, _ = insert(&s, sample("a", "/w"), {"do", "/x", ""}, .Queued)
	testing.expect_value(t, settle(&s, "a", .Completed, "", "", "", "x", 1), Status.Stale)
	r, _ := get(&s, "a")
	testing.expect_value(t, r.state, delegate.State.Queued)
	_, _, _ = claim(&s, "a", 5)
	testing.expect_value(t, progress(&s, "a", 3, 40), Status.Ok)
	r, _ = get(&s, "a")
	testing.expect_value(t, r.state, delegate.State.Running)
	testing.expect_value(t, settle(&s, "a", .Completed, "", "", "u", "first", 5), Status.Ok)
	testing.expectf(t, settle(&s, "a", .Failed_Error, "x", "", "", "second", 6) == .Stale, "M4 a second settle changed the row")
	r, _ = get(&s, "a")
	testing.expect_value(t, r.state, delegate.State.Completed)
	testing.expect_value(t, lost(&s, "a"), Status.Stale)
	testing.expect_value(t, progress(&s, "a", 9, 90), Status.Stale)
	text, _ := answer(&s, "a")
	testing.expect_value(t, text, "first")
	state, cancelled := request_cancel(&s, "a")
	testing.expect_value(t, cancelled, Status.Ok)
	testing.expect_value(t, state, delegate.State.Completed)
}

@(test)
test_answer_round_trips :: proc(t: ^testing.T) {
	f := fixture(t)
	defer done(&f)
	s, _ := open(f.fd, f.path, .Create)
	defer close(&s)
	big := make([]u8, delegate.MAX_ANSWER_BYTES, context.allocator)
	defer delete(big)
	for &c, i in big {c = u8(i % 251)}
	big[0], big[1], big[2] = '"', 0, '\''
	_, _ = insert(&s, sample("a", "/w"), {"do", "/x", ""}, .Starting)
	testing.expect_value(t, settle(&s, "a", .Truncated, "answer_truncated", "", "", string(big), 2_000_000), Status.Ok)
	text, status := answer(&s, "a")
	testing.expect_value(t, status, Status.Ok)
	testing.expect(t, text == string(big))
	r, _ := get(&s, "a")
	testing.expect_value(t, r.answer_bytes, i64(delegate.MAX_ANSWER_BYTES))
	testing.expect_value(t, r.answer_total, i64(2_000_000))
	_, missing := get(&s, "nope")
	testing.expect_value(t, missing, Status.Not_Found)
}

@(test)
test_shared_folder_rule :: proc(t: ^testing.T) {
	f := fixture(t)
	defer done(&f)
	s, _ := open(f.fd, f.path, .Create)
	defer close(&s)
	shared, _ := insert(&s, sample("a", "/w/p"), {"do", "/x", ""}, .Starting)
	testing.expect_value(t, len(shared), 0)
	shared, _ = insert(&s, sample("b", "/w/p/sub"), {"do", "/x", ""}, .Starting)
	testing.expect_value(t, len(shared), 1)
	shared, _ = insert(&s, sample("c", "/w/pq"), {"do", "/x", ""}, .Starting)
	testing.expect_value(t, len(shared), 0)
	shared, _ = insert(&s, sample("d", "/w/p", 1), {"do", "/x", ""}, .Starting)
	testing.expect_value(t, len(shared), 0)
	// A lost drone still counts until its deadline, then not.
	testing.expect_value(t, lost(&s, "a"), Status.Ok)
	testing.expect_value(t, settle(&s, "b", .Completed, "", "", "", "", 0), Status.Ok)
	soon := sample("e", "/w/p")
	soon.started_ms = 1500
	shared, _ = insert(&s, soon, {"do", "/x", ""}, .Starting)
	testing.expect_value(t, len(shared), 1)
	testing.expect_value(t, settle(&s, "e", .Completed, "", "", "", "", 0), Status.Ok)
	later := sample("f", "/w/p")
	later.started_ms = 3000
	shared, _ = insert(&s, later, {"do", "/x", ""}, .Starting)
	testing.expect_value(t, len(shared), 0)
}

@(private)
Prober :: struct {
	fd:    i32,
	bad:   int,
}

@(private)
probe_many :: proc(p: ^Prober) {
	for _ in 0 ..< 1000 {
		if lock_probe(p.fd, "run-x.lock") != .Free {p.bad += 1}
	}
}

@(test)
test_lock_probing :: proc(t: ^testing.T) {
	f := fixture(t)
	defer done(&f)
	testing.expect_value(t, lock_probe(f.fd, "absent.lock"), Lock_State.Free)
	testing.expect_value(t, names(&f), 0)

	// A concurrent probe holds LOCK_SH; another probe must still see Free.
	held: Lock
	testing.expect_value(t, lock_acquire(&held, f.fd, "run-x.lock", true), Lock_State.Free)
	lock_release(&held)
	mine := posix.openat(posix.FD(f.fd), "run-x.lock", {})
	testing.expect(t, flock(i32(mine), LOCK_SH | LOCK_NB) == 0)
	testing.expectf(t, lock_probe(f.fd, "run-x.lock") == .Free, "M7 a shared holder reads as held")
	_ = posix.close(mine)

	testing.expect_value(t, lock_acquire(&held, f.fd, "run-x.lock", false), Lock_State.Free)
	testing.expect_value(t, lock_probe(f.fd, "run-x.lock"), Lock_State.Held)
	lock_release(&held)

	_ = posix.symlinkat("run-x.lock", posix.FD(f.fd), "link.lock")
	testing.expect_value(t, lock_probe(f.fd, "link.lock"), Lock_State.Failed)
	_ = posix.mkdirat(posix.FD(f.fd), "dir.lock", {.IRUSR, .IWUSR, .IXUSR})
	testing.expect_value(t, lock_probe(f.fd, "dir.lock"), Lock_State.Failed)

	_ = lock_acquire(&held, f.fd, "run-x.lock", true)
	lock_release(&held)
	probers: [4]Prober
	threads: [4]^thread.Thread
	for &p, i in probers {
		p.fd = f.fd
		// lifetime: probers outlives the joins below.
		threads[i] = thread.create_and_start_with_poly_data(&p, probe_many)
		testing.expect(t, threads[i] != nil)
	}
	for th in threads {
		if th == nil {continue}
		thread.join(th)
		thread.destroy(th)
	}
	for p in probers {testing.expect_value(t, p.bad, 0)}
}

@(private)
Holder :: struct {
	fd: posix.FD,
}

@(private)
drop_later :: proc(h: Holder) {
	time.sleep(15 * time.Millisecond)
	_ = posix.close(h.fd)
}

@(test)
test_lock_acquiring :: proc(t: ^testing.T) {
	f := fixture(t)
	defer done(&f)
	name_buffer: [64]u8
	name, named := run_lock_name(&name_buffer, "abc")
	testing.expect(t, named)
	testing.expect_value(t, name, "run-abc.lock")
	_, long := run_lock_name(&name_buffer, "0123456789012345678901234567890123456789012345678901234567890")
	testing.expect(t, !long)

	first, second: Lock
	testing.expect_value(t, lock_acquire(&first, f.fd, "a.lock", false), Lock_State.Free)
	testing.expect_value(t, lock_acquire(&second, f.fd, "a.lock", false), Lock_State.Held)
	// Release after the temporary allocator was reused removes exactly its file.
	free_all(context.temp_allocator)
	_ = fmt.tprintf("%s%s", "overwrite", "temporary memory")
	_ = posix.close(posix.openat(posix.FD(f.fd), "other", {.WRONLY, .CREAT}, {.IRUSR, .IWUSR}))
	lock_release(&first)
	testing.expect_value(t, names(&f), 1)

	// A shared lock that is dropped soon does not make the acquire fail.
	seed: Lock
	_ = lock_acquire(&seed, f.fd, "b.lock", true)
	lock_release(&seed)
	testing.expect_value(t, names(&f), 2)
	h := Holder{posix.openat(posix.FD(f.fd), "b.lock", {})}
	testing.expect(t, flock(i32(h.fd), LOCK_SH | LOCK_NB) == 0)
	th := thread.create_and_start_with_poly_data(h, drop_later)
	if !testing.expect(t, th != nil) {
		_ = posix.close(h.fd)
		return
	}
	kept: Lock
	testing.expect_value(t, lock_acquire(&kept, f.fd, "b.lock", true), Lock_State.Free)
	thread.join(th)
	thread.destroy(th)
	lock_release(&kept)
	testing.expect_value(t, names(&f), 2)
	testing.expect_value(t, lock_acquire(&kept, f.fd, "b.lock", true), Lock_State.Free)
	lock_release(&kept)
}

// The counter of this file must match the mise task.
@(test)
test_cancel_and_withdraw :: proc(t: ^testing.T) {
	f := fixture(t)
	defer done(&f)
	s, _ := open(f.fd, f.path, .Create)
	defer close(&s)
	_, _ = insert(&s, sample("a", "/w"), {"do", "/x", ""}, .Queued)
	_, _ = insert(&s, sample("b", "/z"), {"do", "/x", ""}, .Starting)
	_, _ = insert(&s, sample("c", "/q"), {"do", "/x", ""}, .Queued)
	state, status := request_cancel(&s, "a")
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, state, delegate.State.Cancelled)
	_, _, claimed := claim(&s, "a", 1)
	testing.expect_value(t, claimed, Status.Stale)
	state, _ = request_cancel(&s, "b")
	testing.expect_value(t, state, delegate.State.Starting)
	r, _ := get(&s, "b")
	testing.expect(t, r.cancel_requested)
	ids_active, _ := active(&s)
	testing.expect_value(t, len(ids_active), 1)
	testing.expect_value(t, withdraw(&s, "c", "host_stopped"), Status.Ok)
	testing.expect_value(t, withdraw(&s, "b", "x"), Status.Stale)
	all, _ := list(&s, "topic:general")
	testing.expect_value(t, len(all), 3)
	none, _ := list(&s, "topic:other")
	testing.expect_value(t, len(none), 0)
	check_topic_withdrawals(t, &s, f)
}

// Fails exactly one allocation, after left others, and serves every later one.
@(private = "file")
Fail_Once :: struct {
	backing: mem.Allocator,
	left:    int,
	failed:  bool,
}

@(private = "file")
fail_once :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Fail_Once)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 && !f.failed {
			if f.left == 0 {
				f.failed = true
				return nil, .Out_Of_Memory
			}
			f.left -= 1
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

// One read. complete: the exact stored values came back. empty: nothing did.
@(private = "file")
Reading :: proc(s: ^Store) -> (status: Status, complete, empty: bool)

@(private = "file")
read_get :: proc(s: ^Store) -> (Status, bool, bool) {
	r, status := get(s, "a")
	return status, r.id == "a" && r.topic == "topic:general" && r.working_dir == "/w" && r.model == "m" && r.usage == "u" && r.answer_bytes == 11, r.id == "" && r.topic == ""
}

@(private = "file")
read_answer :: proc(s: ^Store) -> (Status, bool, bool) {
	text, status := answer(s, "a")
	return status, text == "kept answer", text == ""
}

@(private = "file")
read_list :: proc(s: ^Store) -> (Status, bool, bool) {
	rows, status := list(s, "")
	return status, len(rows) == 1 && rows[0].id == "a" && rows[0].usage == "u", len(rows) == 0
}

@(private = "file")
read_recent :: proc(s: ^Store) -> (Status, bool, bool) {
	rows, _, status := recent(s, 4)
	return status, len(rows) == 1 && rows[0].usage == "u", len(rows) == 0
}

@(private = "file")
read_timeline :: proc(s: ^Store) -> (Status, bool, bool) {
	rows, _, status := timeline(s, "topic:general", 4)
	return status, len(rows) == 1 && rows[0].start == "do" && rows[0].usage == "u", len(rows) == 0
}

@(private = "file")
read_message :: proc(s: ^Store) -> (Status, bool, bool) {
	text, status := message(s, "a")
	return status, text == "do", text == ""
}

@(private = "file")
read_topics :: proc(s: ^Store) -> (Status, bool, bool) {
	rows, status := topics(s, 4)
	return status, len(rows) == 1 && rows[0].topic == "topic:general" && rows[0].turns == 1, len(rows) == 0
}

@(test)
test_a_failed_copy_is_a_read_failure :: proc(t: ^testing.T) {
	f := fixture(t)
	defer done(&f)
	s, _ := open(f.fd, f.path, .Create)
	defer close(&s)
	_, inserted := insert(&s, sample("a", "/w"), {"do", "/x", "/h"}, .Queued)
	testing.expect_value(t, inserted, Status.Ok)

	// A claim that loses a column is rolled back.
	failures := 0
	for point in 0 ..< 64 {
		failing := Fail_Once{backing = context.temp_allocator, left = point}
		r: Record
		l: Launch
		status: Status
		{
			context.temp_allocator = {fail_once, &failing}
			r, l, status = claim(&s, "a", 5)
		}
		if !failing.failed {
			testing.expect_value(t, status, Status.Ok)
			testing.expect_value(t, l, Launch{"do", "/x", "/h"})
			testing.expect_value(t, r.id, "a")
			break
		}
		failures += 1
		testing.expect_value(t, status, Status.Io)
		testing.expect_value(t, l, Launch{})
		testing.expect_value(t, r.id, "")
		kept, got := get(&s, "a")
		testing.expect_value(t, got, Status.Ok)
		testing.expect_value(t, kept.state, delegate.State.Queued)
	}
	testing.expect(t, failures >= 3, "too few copies were failed")
	testing.expect_value(t, settle(&s, "a", .Completed, "", "", "u", "kept answer", 11), Status.Ok)

	readings := [?]Reading{read_get, read_answer, read_list, read_recent, read_timeline, read_message, read_topics}
	for reading, i in readings {
		refused := 0
		for point in 0 ..< 64 {
			failing := Fail_Once{backing = context.temp_allocator, left = point}
			status: Status
			complete, empty: bool
			{
				context.temp_allocator = {fail_once, &failing}
				status, complete, empty = reading(&s)
			}
			if !failing.failed {
				testing.expectf(t, status == .Ok && complete, "reading %d: %v", i, status)
				break
			}
			refused += 1
			testing.expectf(t, status == .Io && empty, "reading %d point %d: %v", i, point, status)
		}
		testing.expectf(t, refused >= 1, "reading %d was never failed", i)
	}
	free_all(context.temp_allocator)
	check_launch_schema_upgrade(t)
	check_guarded_allocation_refusals(t, &s, f)
}

@(private = "file")
check_guarded_allocation_refusals :: proc(t: ^testing.T, s: ^Store, f: Fixture) {
	policy := policy_fixture(t)
	defer done(&policy)
	if !testing.expect_value(t, ts.seed_default(policy.fd, 1), tp.Reason.None) {return}
	for heap in ([]bool{false, true}) {
		probe: Guard_Probe
		scope := guard_scope(t, &probe, f, policy)
		r := sample("guard-heap" if heap else "guard-temp", "/allocator-owned")
		l := Launch{"call", "/fixture", "/home"}
		raw: string
		for before in ([]int{-1, int(delegate.State.Queued), int(delegate.State.Starting)}) {
			completed := false
			for point in 0 ..< 128 {
				failing := Fail_Once{backing = context.allocator if heap else context.temp_allocator, left = point}
				result: Topic_Result
				selected: string
				{
					if heap {
						context.allocator = {fail_once, &failing}
					} else {
						context.temp_allocator = {fail_once, &failing}
					}
					switch before {
					case -1:
						_, selected, result = authorized_insert(s, scope, r, l, .Queued, {mode = .Hosted, explicit = true})
					case int(delegate.State.Queued):
						_, _, selected, result = authorized_claim(s, scope, r.id, 123)
					case int(delegate.State.Starting):
						result = authorized_start(s, scope, r, l, raw, &probe, guard_start)
					}
				}
				if !failing.failed {
					if !testing.expect(t, result.status == .Ok && result.reason == .Allowed) {return}
					if before != int(delegate.State.Starting) {
						if !testing.expect(t, selected != "") {return}
						raw = selected
					}
					completed = true
					break
				}
				if !testing.expectf(t, result.reason != .Allowed && probe.starts == 0,
					"guard allocation %d (heap=%v, state=%d): %v", point, heap, before, result) {return}
				kept, found := get(s, r.id)
				if before == -1 {
					_, evidence := read_grant(s, r.id)
					testing.expect(t, found == .Not_Found && evidence == .Not_Found)
				} else {
					testing.expect(t, found == .Ok && int(kept.state) == before)
				}
			}
			if !testing.expect(t, completed) {return}
		}
		testing.expect_value(t, probe.starts, 1)
	}
}

@(test)
test_a_failed_id_copy_or_growth_hides_no_drone :: proc(t: ^testing.T) {
	f := fixture(t)
	defer done(&f)
	s, _ := open(f.fd, f.path, .Create)
	defer close(&s)
	// Enough active drones that the list grows more than once.
	wanted: [20]string
	for &id, i in wanted {
		id = fmt.tprintf("d%02d", i)
		_, inserted := insert(&s, sample(id, "/w", 1), {"do", "/x", "/h"}, .Starting)
		testing.expect_value(t, inserted, Status.Ok)
	}
	for id in ([]string{"q0", "q1"}) {
		_, inserted := insert(&s, sample(id, "/w", 1), {"do", "/x", "/h"}, .Queued)
		testing.expect_value(t, inserted, Status.Ok)
	}
	failures := 0
	for point in 0 ..< 64 {
		failing := Fail_Once{backing = context.temp_allocator, left = point}
		found: []string
		status: Status
		{
			context.temp_allocator = {fail_once, &failing}
			found, status = active(&s)
		}
		if !failing.failed {
			testing.expect_value(t, status, Status.Ok)
			if testing.expect_value(t, len(found), len(wanted)) {
				for id, i in found {testing.expect_value(t, id, wanted[i])}
			}
			break
		}
		failures += 1
		testing.expect_value(t, status, Status.Io)
		testing.expect_value(t, len(found), 0)
	}
	testing.expect(t, failures > len(wanted), "the copies and growths were not all failed")
	for point in 0 ..< 8 {
		failing := Fail_Once{backing = context.temp_allocator, left = point}
		id: string
		status: Status
		{
			context.temp_allocator = {fail_once, &failing}
			id, status = oldest_queued(&s)
		}
		if !failing.failed {
			testing.expect_value(t, status, Status.Ok)
			testing.expect_value(t, id, "q0")
			break
		}
		testing.expect_value(t, status, Status.Io)
		testing.expect_value(t, id, "")
	}
	free_all(context.temp_allocator)
}

@(test)
test_a_failed_creator_close_opens_nothing :: proc(t: ^testing.T) {
	f := fixture(t)
	defer done(&f)
	sqlite_opens = 0
	fail_creator_close = true
	defer fail_creator_close = false
	refused, status := open(f.fd, f.path, .Create)
	defer close(&refused)
	testing.expect(t, !fail_creator_close, "the creator close was never reached")
	testing.expect_value(t, status, Status.Io)
	testing.expect_value(t, refused, Store{})
	testing.expect_value(t, sqlite_opens, 0)
	// The private leaf stays, and the next call admits and initializes it.
	s, again := open(f.fd, f.path, .Create)
	defer close(&s)
	testing.expect_value(t, again, Status.Ok)
	testing.expect_value(t, sqlite_opens, 1)
	free_all(context.temp_allocator)
}
