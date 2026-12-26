// The only package of `noko gc` that deletes. odin/gcsweep decides what may go
// and odin/gcsweep/local observes. Nothing here runs without mode Apply.
package gcsweep_remove

import gs ".."
import tr "../../taskreconcile"

// Borrowed by `run_store` for the duration of the call.
Store_Request :: struct {
	database, artifact_root: string, // absolute
	default_layout:          bool, // both paths are the built-in defaults
	mode:                    gs.Mode,
	results, messages:       gs.Limits,
	independent:             bool, // messages have their own policy
	kept:                    []string,
	now:                     tr.Instant,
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
}

when FAULTS {
	// A hook that returns false stops the run there as if the process had died.
	fault_hook: proc(point: Fault_Point, name: string) -> bool
}

when FAULTS {
	// Lowers MAX_LINKS for a test, zero for the real bound.
	test_link_cap: int
	// Full-table steps of the last family and link rechecks.
	recheck_family_steps, recheck_link_steps: int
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
