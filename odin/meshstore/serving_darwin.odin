#+build darwin
package meshstore

// What a server and a reset share. Servers hold the mesh directory shared from
// the read of their configuration until they end; a reset takes it alone. The
// kernel drops either lock when its process dies.
//
// The sub tasks and runs of odin/meshserve name no environment, so a reset
// moves both out of active lookup. Their rows stay in numbered history tables.

import "core:fmt"
import "core:sys/posix"

@(private)
LOCK_SH :: i32(1)
@(private)
LOCK_EX :: i32(2)
@(private)
LOCK_NB :: i32(4)

// Release with release_serving. held is false when there is no mesh directory.
Serving :: struct {
	dir:  posix.FD,
	held: bool,
}

// Busy while another holder conflicts. Never waits.
@(private)
lock_directory :: proc(dir: posix.FD, mode: i32) -> Error {
	for {
		if mesh_flock(i32(dir), mode | LOCK_NB) == 0 {return .None}
		e := posix.errno()
		if e == .EINTR {continue}
		return e == .EWOULDBLOCK ? .Busy : .IO
	}
}

// Join the servers of an existing store. Creates nothing.
hold_serving :: proc(root: string) -> (hold: Serving, err: Error) {
	root_fd := open_root(root) or_return
	defer posix.close(root_fd)
	dir, present := open_subdir(root_fd, false) or_return
	if !present {return {}, .None}
	if locked := lock_directory(dir, LOCK_SH); locked != .None {
		posix.close(dir)
		return {}, locked
	}
	return {dir, true}, .None
}

release_serving :: proc(hold: ^Serving) {
	if hold.held {posix.close(hold.dir)}
	hold^ = {}
}

@(private)
table_exists :: proc(db: rawptr, name: string) -> (exists: bool, err: Error) {
	n := scalar(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND lower(name)=?1", name) or_return
	return n != 0, .None
}

// The one index of odin/meshserve over the tasks that are not ended. It covers
// the counts and orders the claim by (created_at, rowid). Index names are global,
// so a reset drops it before its table moves aside and the next server makes it
// again on the new table. An object of this name with any other definition is
// not ours and is left where it is.
SUB_TASKS_LIVE_INDEX :: "sub_tasks_live"
SUB_TASKS_LIVE_DDL :: "CREATE INDEX sub_tasks_live ON sub_tasks(status, created_at) WHERE status <> 'terminal'"

// A task that is neither pending nor ended. An unknown status counts, since
// nothing proves that no agent works on it.
@(private)
active_tasks :: proc(db: rawptr) -> (active: bool, err: Error) {
	if !(table_exists(db, "sub_tasks") or_return) {return false, .None}
	n := scalar(db, "SELECT count(*) FROM sub_tasks WHERE status IS NULL OR status NOT IN ('pending','terminal')") or_return
	return n != 0, .None
}

// Rename both tables, whatever their layout, to the next free history number.
@(private)
retire_tasks :: proc(db: rawptr) -> Error {
	next := scalar(db, "SELECT COALESCE(MAX(CAST(substr(name, instr(name,'_reset_')+7) AS INTEGER)),0)+1 FROM sqlite_master WHERE name GLOB 'sub_tasks_reset_[0-9]*' OR name GLOB 'sub_runs_reset_[0-9]*'") or_return
	owned := scalar(db, "SELECT count(*) FROM sqlite_master WHERE type='index' AND name=?1 AND tbl_name='sub_tasks' AND sql=?2", SUB_TASKS_LIVE_INDEX, SUB_TASKS_LIVE_DDL) or_return
	if owned != 0 {
		change(db, "DROP INDEX " + SUB_TASKS_LIVE_INDEX) or_return
	}
	if table_exists(db, "sub_tasks") or_return {
		change(db, fmt.ctprintf("ALTER TABLE sub_tasks RENAME TO sub_tasks_reset_%d", next)) or_return
	}
	if table_exists(db, "sub_runs") or_return {
		change(db, fmt.ctprintf("ALTER TABLE sub_runs RENAME TO sub_runs_reset_%d", next)) or_return
	}
	return .None
}
