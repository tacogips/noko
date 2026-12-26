#+test
#+build darwin
package specialisthost

// Admission of the database leaf against the locks of this process. The other
// process is the system sqlite3, which gives up at once on a locked database.

import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import "testfds"

@(private = "file")
Race :: struct {
	directory:                                 i32,
	database:                                  cstring,
	notice, release, entering, locked, unlock: sync.Sema,
	creator, opener:                           Status,
	// Set by the creator before its one notice: it stands before its close.
	paused, writer:                            bool,
}

// The creator's race, for its hook. Set only on that thread.
@(private = "file", thread_local)
creating: ^Race

@(private = "file")
pause :: proc() {
	creating.paused = true
	sync.sema_post(&creating.notice)
	sync.sema_wait(&creating.release)
}

// Posts notice exactly once: paused at the hook, or finished without it.
@(private = "file")
create_leaf :: proc(r: ^Race) {
	creating = r
	before_leaf_close = pause
	r.creator = check_leaf(r.directory, true)
	before_leaf_close = nil
	creating = nil
	if !r.paused {sync.sema_post(&r.notice)}
}

// Admits the same leaf and takes the writer until told to let go.
@(private = "file")
open_and_lock :: proc(r: ^Race) {
	sync.sema_post(&r.entering)
	r.opener = check_leaf(r.directory, true)
	db: rawptr
	if r.opener == .Ok && sqlite3_open_v2(r.database, &db, OPEN_READWRITE | OPEN_NOFOLLOW, nil) == SQLITE_OK {
		r.writer = begin(db)
	}
	sync.sema_post(&r.locked)
	sync.sema_wait(&r.unlock)
	if db != nil {
		if r.writer {_, _ = execute(db, "ROLLBACK")}
		_ = sqlite3_close(db)
	}
}

// True when another process got the writer. process_exec reaps its child.
@(private = "file")
other_process_can_write :: proc(t: ^testing.T, database: string) -> bool {
	state, out, complaint, err := os.process_exec(
		{command = {"/usr/bin/sqlite3", "-batch", "-bail", "-init", "/dev/null", database, "BEGIN IMMEDIATE;", "ROLLBACK;"}},
		context.allocator,
	)
	defer delete(out)
	defer delete(complaint)
	testing.expect(t, err == nil)
	if !state.success {testing.expect(t, strings.contains(string(complaint), "locked"), string(complaint))}
	return state.success
}

@(test)
a_creator_close_cannot_drop_a_later_writers_lock :: proc(t: ^testing.T) {
	made, merr := os.make_directory_temp("", "specialist-admit-*", context.allocator)
	if !testing.expect(t, merr == nil) {return}
	defer delete(made)
	defer os.remove_all(made)
	path, perr := strings.clone_to_cstring(made, context.temp_allocator)
	database, derr := strings.concatenate({made, "/", DATABASE_NAME}, context.temp_allocator)
	if !testing.expect(t, perr == nil && derr == nil) {return}
	name, nerr := strings.clone_to_cstring(database, context.temp_allocator)
	if !testing.expect(t, nerr == nil) {return}
	directory := posix.open(path, {.DIRECTORY, .CLOEXEC})
	if !testing.expect(t, directory >= 0) {return}
	defer posix.close(directory)

	// A failed close publishes nothing; the next admission takes the file.
	fail_leaf_close = true
	defer fail_leaf_close = false
	if !testing.expect_value(t, check_leaf(i32(directory), true), Status.Store_Failed) {return}
	if !testing.expect(t, !fail_leaf_close, "the creator close was never reached") {return}
	if !testing.expect_value(t, check_leaf(i32(directory), true), Status.Ok) {return}

	// A creator that finds the leaf never reaches the hook and still gives notice.
	found := Race{directory = i32(directory)}
	// lifetime: found is on this frame; the worker is joined before it returns
	finder := thread.create_and_start_with_poly_data(&found, create_leaf)
	if !testing.expect(t, finder != nil) {return}
	sync.sema_wait(&found.notice)
	// Were it paused, it could only be joined after this release.
	if found.paused {sync.sema_post(&found.release)}
	thread.destroy(finder)
	testing.expect(t, !found.paused)
	testing.expect_value(t, found.creator, Status.Ok)
	if !testing.expect(t, posix.unlinkat(directory, DATABASE_NAME, {}) == .OK) {return}

	r := Race{directory = i32(directory), database = name}
	// lifetime: r, its path and the directory are this frame's; both workers are
	// joined before it returns
	creator := thread.create_and_start_with_poly_data(&r, create_leaf)
	if !testing.expect(t, creator != nil) {return}
	sync.sema_wait(&r.notice)
	if !testing.expect(t, r.paused, "the creator finished without reaching its close") {
		thread.destroy(creator)
		return
	}
	// lifetime: as above
	opener := thread.create_and_start_with_poly_data(&r, open_and_lock)
	if !testing.expect(t, opener != nil) {
		sync.sema_post(&r.release)
		thread.destroy(creator)
		return
	}
	sync.sema_wait(&r.entering)
	free_gate := sync.mutex_try_lock(&leaf_gate)
	if free_gate {sync.mutex_unlock(&leaf_gate)}
	testing.expect(t, !free_gate, "the gate is open while the creator holds its descriptor")
	early := sync.sema_wait_with_timeout(&r.locked, 300 * time.Millisecond)
	testing.expect(t, !early, "another opener passed admission before the creator closed")
	sync.sema_post(&r.release)
	thread.destroy(creator)
	if !early {sync.sema_wait(&r.locked)}
	testing.expect_value(t, r.creator, Status.Ok)
	testing.expect_value(t, r.opener, Status.Ok)
	testing.expect(t, r.writer)
	testing.expect(t, !other_process_can_write(t, database), "the creator's close dropped the writer's lock")
	sync.sema_post(&r.unlock)
	thread.destroy(opener)
	testing.expect(t, other_process_can_write(t, database))
	free_all(context.temp_allocator)
}

// Refuses one temporary allocation, counted from one.
// lifetime: the test owns it while it is the temporary allocator.
@(private = "file")
Path_Memory :: struct {
	calls, fail_at: int,
	inner:          runtime.Allocator,
}

@(private = "file")
path_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	m := (^Path_Memory)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		m.calls += 1
		if m.calls == m.fail_at {return nil, .Out_Of_Memory}
	}
	return m.inner.procedure(m.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

// open_store with the temporary allocation fail_at refused.
@(private = "file")
refusing_open :: proc(root: string, access: Access, fail_at: int) -> (Store, Status, int) {
	memory := Path_Memory{fail_at = fail_at, inner = context.temp_allocator}
	context.temp_allocator = {path_proc, &memory}
	store, status := open_store(root, access, open_directory_fixture)
	return store, status, memory.calls
}

// Each name of the walk, the database path and its C string are refused alone,
// for a store that has to be made and for one that exists. SQLite opens a
// temporary database for a nil name, which would answer Ok or Absent here.
@(test)
a_refused_path_allocation_opens_no_store :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the roots
	base, ok := fixture_open(t, "specialist-paths")
	if !ok {return}
	defer fixture_close(&base)
	root, unjoined := strings.concatenate({base.root, "/made"}, context.temp_allocator)
	if !testing.expect(t, unjoined == nil) {return}
	name, uncloned := strings.clone_to_cstring(root, context.temp_allocator)
	if !testing.expect(t, uncloned == nil) {return}
	defer fixture_remove(root)
	// One name for each component, then the joined path and its C string.
	parts := strings.count(root, "/")
	before, listed := testfds.take()
	if !testing.expect(t, listed, "the open descriptors were not listed") {return}
	defer testfds.destroy(&before)
	for fail_at in 1 ..= parts + 2 {
		store, status, calls := refusing_open(root, .Create, fail_at)
		testing.expect_value(t, status, Status.Store_Failed)
		testing.expect(t, store.db == nil)
		testing.expect_value(t, calls, fail_at)
		// The new directory exists only once its own name was built.
		made: posix.stat_t
		testing.expect_value(t, posix.lstat(name, &made) == .OK, fail_at > parts)
		testing.expect(t, testfds.same(before), "a refused open kept a descriptor")
		// The leaf, too, so that the next round starts as this one did.
		fixture_remove(root)
	}
	store, status, _ := refusing_open(root, .Create, 0)
	testing.expect_value(t, status, Status.Ok)
	close_store(&store)

	for fail_at in 1 ..= parts + 2 {
		refused, failed, _ := refusing_open(root, .Write, fail_at)
		testing.expect_value(t, failed, Status.Store_Failed)
		testing.expect(t, refused.db == nil)
		testing.expect(t, testfds.same(before))
	}
	again, reopened, _ := refusing_open(root, .Write, 0)
	testing.expect_value(t, reopened, Status.Ok)
	close_store(&again)
}
