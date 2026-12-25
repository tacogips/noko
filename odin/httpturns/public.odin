package httpturns

// The seam between a sealed turn and the one public transport of the process
// (docs/migration/noko-http-models.md). This package owns the binding, the
// credential header, the limits and the settlement. It never imports the
// transport. A host that has none installed keeps every public binding
// Public_Unavailable, before any credential is read.
//
// lifetime: the installed table is written once by the main thread before any
// worker exists and is never changed or freed.

import "core:mem"
import "core:sync"
import "../adapter"
import http "../../vendor/odin-http-client/odin/http"

// Live control of one public exchange. All four fields are required. The
// callbacks run on the calling thread only and must not start a turn.
Public_Control :: struct {
	ctx:         rawptr,
	cancelled:   proc(ctx: rawptr) -> bool,
	revoked:     proc(ctx: rawptr) -> bool,
	now_ms:      proc(ctx: rawptr) -> u64,
	deadline_ms: u64, // absolute, on the clock of now_ms
}

// What the transport observed. `clean` is false after any session fault or a
// cleanup that was not proven, and then a complete response is not a success.
Public_End :: struct {
	clean:          bool,
	possible_write: bool,
	dials, writes:  int,
}

// One blocking exchange: at most one dial, one connection and one request.
// `req` borrows its header and body bytes until the return. The response is
// owned by the caller when the failure is None and is released with
// http.response_destroy.
Public_Perform :: #type proc(route: adapter.Route, model: string, ctl: Public_Control, req: http.Request, a: mem.Allocator) -> (http.Response, http.Failure, Public_End)

@(private)
Installed :: struct {
	state:   u32, // atomic: 0 none, 1 being written, 2 installed
	perform: Public_Perform,
}

@(private)
g_public: Installed

// Installs the transport of this process. Only the first call wins.
install_public :: proc "contextless" (perform: Public_Perform) -> bool {
	if perform == nil {
		return false
	}
	if _, won := sync.atomic_compare_exchange_strong(&g_public.state, 0, 1); !won {
		return false
	}
	g_public.perform = perform
	sync.atomic_store(&g_public.state, 2)
	return true
}

public_installed :: proc "contextless" () -> bool {
	return sync.atomic_load(&g_public.state) == 2
}

@(private)
public_cancelled :: proc(ctx: rawptr) -> bool {
	ex := (^Exchange)(ctx)
	return stop_check(ex) && ex.stop == .Cancelled
}

@(private)
public_revoked :: proc(ctx: rawptr) -> bool {
	ex := (^Exchange)(ctx)
	return stop_check(ex) && ex.stop == .Revoked
}

@(private)
public_now :: proc(ctx: rawptr) -> u64 {
	return now_ms((^Exchange)(ctx))
}

// A response that parsed completely over a session that faulted is a failure.
@(private)
public_failure :: proc "contextless" (fail: http.Failure, end: Public_End) -> http.Failure {
	if fail.err == .None && !end.clean {
		return http.Failure{err = .Socket_Io, phase = .Done}
	}
	return fail
}

@(private)
send_public :: proc(ex: ^Exchange, req: http.Request) -> (fail: http.Failure) {
	ctl := Public_Control {
		ctx         = ex,
		cancelled   = public_cancelled,
		revoked     = public_revoked,
		now_ms      = public_now,
		deadline_ms = ex.control.deadline_ms,
	}
	resp, failure, end := g_public.perform(ex.route, ex.model, ctl, req, ex.alloc)
	if failure.err == .None {
		http.response_destroy(&resp)
	}
	ex.counts.dials += end.dials
	ex.counts.writes += end.writes
	ex.possible_write = ex.possible_write || end.possible_write
	return public_failure(failure, end)
}
