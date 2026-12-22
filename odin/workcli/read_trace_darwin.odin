#+build darwin
package workcli

// Verification-only trace of the shared typed read. READ_BARRIER is false in
// every normal build and then nothing below exists and read_query has no branch
// for it. A verification build sets -define:WORKBOARD_READ_BARRIER=true. The
// trace counts the real opens, snapshots, callbacks and releases of read_query
// and arms the store barrier of the one handle that read opens. The hook is
// consumed by that handle, so it fires at most once and never for a writer.

import store "../workboard/store"

READ_BARRIER :: store.READ_BARRIER

when READ_BARRIER {
	Read_Trace :: struct {
		dir_opens:      int, // directory descriptors acquired
		dir_closes:     int,
		store_opens:    int,
		store_closes:   int,
		snapshots:      int, // snapshot calls, failed or not
		callbacks:      int, // consumer calls
		state_releases: int,
		view_releases:  int,
	}

	// Armed by one verification test at a time. Cleared by read_trace_reset.
	read_trace: Read_Trace
	read_fire:  proc(ctx: rawptr)
	read_ctx:   rawptr

	read_trace_reset :: proc() {
		read_trace, read_fire, read_ctx = {}, nil, nil
	}

	// Fire once inside the next read, after the image bytes were read and before
	// the read point is confirmed.
	read_trace_arm :: proc(fire: proc(ctx: rawptr), ctx: rawptr) {
		read_fire, read_ctx = fire, ctx
	}
}
