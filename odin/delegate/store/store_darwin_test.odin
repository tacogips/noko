#+test
package delegatestore

import delegate "../"
import "core:fmt"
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
}
