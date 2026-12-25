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
}

when FAULTS {
	// A hook that returns false stops the run there as if the process had died.
	fault_hook: proc(point: Fault_Point, name: string) -> bool
}

@(private)
proceed :: proc(point: Fault_Point, name: string) -> bool {
	when FAULTS {
		if fault_hook != nil {return fault_hook(point, name)}
	}
	return true
}
