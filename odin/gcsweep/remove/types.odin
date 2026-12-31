// The only package of `noko gc` that deletes. odin/gcsweep decides what may go
// and odin/gcsweep/local observes. Nothing here runs without mode Apply.
package gcsweep_remove

import gs ".."
import tr "../../taskreconcile"

Stop :: proc() -> bool

Store_Parent :: struct {
	device, inode: u64,
}

@(private)
stopping :: proc(stop: Stop) -> bool {return stop != nil && stop()}

// Borrowed by `run_store` for the duration of the call.
Store_Request :: struct {
	database, artifact_root: string, // absolute
	default_layout:          bool, // both paths are the built-in defaults
	mode:                    gs.Mode,
	results, messages:       gs.Limits,
	independent:             bool, // messages have their own policy
	kept:                    []string,
	now:                     tr.Instant,
	stop:                    Stop,
	parent:                  Maybe(Store_Parent), // automatic reservation binds the database directory
}

// Borrowed by `remove_logs` for the duration of the call.
Logs_Request :: struct {
	base:    string,
	parts:   []string,
	kind:    gs.Kind,
	entries: []gs.Log_Entry, // from observe_logs
	limits:  gs.Limits,
	now_ns:  i128,
	mode:    gs.Mode,
	stop:    Stop,
}

// Sessions of one store. A larger store is refused.
MAX_SESSIONS :: 1_000_000
MAX_LINKS :: 4_000_000
// Protected families listed in one category.
MAX_LISTED :: 50
// Artifact directory bounds.
MAX_ARTIFACT_ENTRIES :: 100_000
MAX_ARTIFACT_DEPTH :: 128
MARKER_NAME :: ".noko-artifact-owner.json"
MAX_MARKER_BYTES :: 64 * 1024

// Fault hooks exist only in builds that define GCDELETE_FAULTS.
FAULTS :: #config(GCDELETE_FAULTS, false)

Fault_Point :: enum u8 {
	Before_Locks, // the plan exists and no family lock is held
	Before_Begin, // the member locks are held
	Before_Commit, // the rows are deleted inside the open transaction
	After_Commit, // committed, secondary cleanup not started
	Before_Unlink, // a selected log is about to be opened
	Before_Marker, // an artifact directory is empty but for its marker
	Before_Rmdir, // its marker is gone and the directory is not
	Before_Record_Open, // a cleanup record was examined and is about to be opened
	Before_Install, // a record is written and not yet under its name
	Before_Forget, // the directory is gone and its record is not
	Before_Skip, // the reason for a kept directory is about to be recorded
	Automatic_Before_Write,
	Automatic_Before_Sync,
	Automatic_After_Close,
	Automatic_Before_Replace,
	Automatic_Before_Parent_Sync,

}

// The reads and writes of one file that a test can script.
Transfer :: enum u8 {
	Marker_Read,
	Record_Read,
	Stage_Write,
}

// Interrupted reads or writes accepted in a row. Progress starts the count anew,
// so a signal storm cannot hold the family locks for ever.
TRANSFER_RETRIES :: 16

// Records held from the pending queue at one time.
PENDING_PAGE :: 64

when FAULTS {
	// A hook that returns false stops the run there as if the process had died.
	fault_hook: proc(point: Fault_Point, name: string) -> bool
}

when FAULTS {
	// Lowers MAX_LINKS for a test, zero for the real bound.
	test_link_cap: int
	// Full-table steps of the last family and link rechecks.
	recheck_family_steps, recheck_link_steps: int
	// Scripts one read or write: an interruption instead of the system call, or
	// with `room` above zero a shorter one.
	transfer_hook: proc(kind: Transfer) -> (interrupted: bool, room: int)
	// The most pending records any page held, a test resets it.
	pending_page_peak: int
}

// The room of the next system call, and whether it is replaced by an
// interruption.
@(private)
scripted_transfer :: proc(kind: Transfer, room: int) -> (int, bool) {
	when FAULTS {
		if transfer_hook != nil {
			interrupted, limit := transfer_hook(kind)
			if limit > 0 {return min(room, limit), interrupted}
			return room, interrupted
		}
	}
	return room, false
}

@(private)
link_limit :: proc() -> int {
	when FAULTS {
		if test_link_cap > 0 {return test_link_cap}
	}
	return MAX_LINKS
}

@(private)
proceed :: proc(point: Fault_Point, name: string) -> bool {
	when FAULTS {
		if fault_hook != nil {return fault_hook(point, name)}
	}
	return true
}
