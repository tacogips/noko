#+test
#+build darwin
package gcsweep_remove

import gsl "../local"
import "core:fmt"
import "core:sys/posix"
import "core:testing"

@(private = "file")
automatic_test_bytes :: proc(path: string) -> (bytes: [AUTO_BYTES]u8) {
	fd := posix.open(c_path(path), {.NOFOLLOW})
	assert(fd >= 0)
	assert(auto_transfer(fd, bytes[:], false))
	assert(posix.close(fd) == .OK)
	return
}

@(test)
automatic_record_requires_its_lock_and_examined_predecessor :: proc(t: ^testing.T) {
	f := fixture()
	lock, competitor: Automatic_Lock
	testing.expect_value(t, automatic_lock(&lock, f.sessions, "db", false, true), Automatic_State.Absent)
	testing.expect(t, !exists(fmt.tprintf("%s/.noko", f.sessions)))
	if !testing.expect_value(t, automatic_lock(&lock, f.sessions, "db", true, true), Automatic_State.Held) {return}
	defer testing.expect(t, automatic_close(&lock))
	testing.expect_value(t, automatic_lock(&competitor, f.sessions, "db", false, true), Automatic_State.Busy)
	seen: gsl.Stat
	_, absent := automatic_read(&lock, &seen)
	testing.expect_value(t, absent, Automatic_Record_State.Missing)
	record := Automatic_Record{owner = {0 = 1}, policy = {0 = 2}}
	testing.expect(t, automatic_write(&lock, record, {}, false))
	previous, readable := automatic_read(&lock, &seen)
	testing.expect_value(t, readable, Automatic_Record_State.Read)
	testing.expect_value(t, previous, record)

	record.previous = 120
	testing.expect(t, automatic_write(&lock, record, seen, true))
	testing.expect(t, !automatic_write(&lock, previous, seen, true))
	disarm, state := automatic_read(&lock, &seen)
	testing.expect_value(t, state, Automatic_Record_State.Read)
	disarm.policy = {}
	testing.expect(t, automatic_write(&lock, disarm, seen, true))
	retained, disarmed := automatic_read(&lock, &seen)
	testing.expect_value(t, disarmed, Automatic_Record_State.Read)
	testing.expect_value(t, retained, disarm)

	// Copying the bytes to a different (even otherwise private) lock path
	// cannot give that target the authority or the attempt history.
	testing.expect(t, automatic_close(&lock))
	if !testing.expect_value(t, automatic_lock(&competitor, f.artifacts, "db", true, true), Automatic_State.Held) {return}
	defer testing.expect(t, automatic_close(&competitor))
	src := fmt.tprintf("%s/.noko/retention-db.state", f.sessions)
	dst := fmt.tprintf("%s/.noko/retention-db.state", f.artifacts)
	bytes := automatic_test_bytes(src)
	write_file(dst, string(bytes[:]))
	_, invalid := automatic_read(&competitor, &seen)
	testing.expect_value(t, invalid, Automatic_Record_State.Invalid)
}

@(test)
automatic_record_refuses_substituted_lock_or_stamp :: proc(t: ^testing.T) {
	f := fixture()
	lock: Automatic_Lock
	if !testing.expect_value(t, automatic_lock(&lock, f.sessions, "db", true, true), Automatic_State.Held) {return}
	defer testing.expect(t, automatic_close(&lock))
	r := Automatic_Record{owner = {0 = 1}, policy = {0 = 2}}
	testing.expect(t, automatic_write(&lock, r, {}, false))
	seen: gsl.Stat
	_, state := automatic_read(&lock, &seen)
	testing.expect_value(t, state, Automatic_Record_State.Read)
	root := fmt.tprintf("%s/.noko", f.sessions)
	record := fmt.tprintf("%s/retention-db.state", root)
	alias := fmt.tprintf("%s/alias", root)
	other := fmt.tprintf("%s/new", root)
	bytes := automatic_test_bytes(record)
	testing.expect_value(t, posix.link(c_path(record), c_path(alias)), posix.result.OK)
	_, state = automatic_read(&lock, &seen)
	testing.expect_value(t, state, Automatic_Record_State.Invalid)
	testing.expect_value(t, posix.unlink(c_path(alias)), posix.result.OK)
	write_file(other, string(bytes[:]))
	testing.expect_value(t, posix.rename(c_path(other), c_path(record)), i32(0))
	testing.expect(t, !automatic_write(&lock, r, seen, true))
	lock_path := fmt.tprintf("%s/retention-db.lock", root)
	testing.expect_value(t, posix.rename(c_path(lock_path), c_path(alias)), i32(0))
	write_file(lock_path, "")
	testing.expect(t, !automatic_bound(&lock))
}

when FAULTS {
	@(private = "file")
	auto_cut: Fault_Point

	@(test)
	automatic_stamp_faults_leave_only_a_valid_previous_or_new_record :: proc(t: ^testing.T) {
		for point in ([5]Fault_Point{.Automatic_Before_Write, .Automatic_Before_Sync, .Automatic_After_Close,
			.Automatic_Before_Replace, .Automatic_Before_Parent_Sync}) {
			f := fixture()
			lock: Automatic_Lock
			if !testing.expect_value(t, automatic_lock(&lock, f.sessions, "db", true, true), Automatic_State.Held) {return}
			defer testing.expect(t, automatic_close(&lock))
			record := Automatic_Record{owner = {0 = 1}, policy = {0 = 2}}
			testing.expect(t, automatic_write(&lock, record, {}, false))
			seen: gsl.Stat
			_, state := automatic_read(&lock, &seen)
			testing.expect_value(t, state, Automatic_Record_State.Read)
			record.previous = 3
			auto_cut = point
			fault_hook = proc(point: Fault_Point, _: string) -> bool {return auto_cut != point}
			testing.expect(t, !automatic_write(&lock, record, seen, true))
			fault_hook = nil
			current, current_state := automatic_read(&lock, &seen)
			testing.expect_value(t, current_state, Automatic_Record_State.Read)
			testing.expect_value(t, current.previous, record.previous if point == .Automatic_Before_Parent_Sync else nil)
			record.previous = 4
			testing.expect(t, automatic_write(&lock, record, seen, true))
		}
	}
}

@(test)
automatic_user_binding_finds_the_same_lock_without_runtime_configuration :: proc(t: ^testing.T) {
	f := fixture()
	home := f.artifacts
	testing.expect(t, automatic_prepare_home(home, false))
	key := automatic_database_key("runtime.sqlite")
	lock: Automatic_Lock
	if !testing.expect_value(t, automatic_lock(&lock, f.sessions, string(key[:]), true, true), Automatic_State.Held) {return}
	defer testing.expect(t, automatic_close(&lock))
	wrong_leaf := fmt.tprintf("%s/other.sqlite", f.sessions)
	testing.expect(t, !automatic_bind_user(&lock, home, wrong_leaf))
	testing.expect(t, automatic_bind_user(&lock, home, f.database))
	buf: [gsl.MAX_PATH]u8
	located, state := automatic_binding(home, buf[:])
	testing.expect_value(t, state, Automatic_Record_State.Read)
	testing.expect_value(t, located, f.database)
	testing.expect(t, !automatic_unbind_user(&lock, home, wrong_leaf))
	testing.expect(t, automatic_unbind_user(&lock, home, f.database))
	_, state = automatic_binding(home, buf[:])
	testing.expect_value(t, state, Automatic_Record_State.Missing)
}

when FAULTS {
	@(private = "file")
	auto_stopped: bool

	@(test)
	automatic_stop_rolls_back_or_leaves_committed_cleanup_pending :: proc(t: ^testing.T) {
		for cut in ([2]Fault_Point{.Before_Commit, .After_Commit}) {
			f := fixture()
			add_old_family(f)
			old := fmt.tprintf("%s/old", f.artifacts)
			make_directory(old)
			result := fmt.tprintf("%s/result", old)
			write_file(result, "owned fixture")
			r := request(f)
			r.stop = proc() -> bool {return auto_stopped}
			auto_cut, auto_stopped = cut, false
			fault_hook = proc(point: Fault_Point, _: string) -> bool {
				if point == auto_cut {auto_stopped = true}
				return true
			}
			out := apply(r)
			fault_hook = nil
			testing.expect(t, auto_stopped)
			testing.expect(t, exists(result))
			remaining := count(f, "SELECT count(*) FROM workflow_runtime_snapshots")
			if cut == .Before_Commit {
				testing.expect_value(t, remaining, i64(2))
				testing.expect_value(t, out.results.removed_count, u64(0))
			} else {
				testing.expect_value(t, remaining, i64(0))
				testing.expect_value(t, out.results.removed_count, u64(1))
				testing.expect_value(t, out.results.pending, u64(2))
			}
			auto_stopped = false
			again := apply(r)
			testing.expect_value(t, again.results.pending, u64(0))
			testing.expect(t, !exists(old))
		}
	}
}
