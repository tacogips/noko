package providertransport

// Host surface of the trust launch (docs/migration/noko-transport-launch.md).
// A trusted host calls host_entry first thing in main, reserves on the opaque
// handle before it hands out the dialer, and releases on abandonment. The
// launch machinery stays private to the per-platform files. Without the build
// opt in (NOKO_LAUNCH_ACCEPTANCE) every call here is refused, so production
// dials stay closed until the full acceptance review.

import "core:c"
import "../../vendor/odin-http-client/odin/http"

// Offline acceptance builds define NOKO_LAUNCH_ACCEPTANCE=true. The later
// reviewed CLI integration replaces this gate. ADAPTER_READY and
// PUBLIC_TRANSPORT_READY stay false regardless.
LAUNCH_ACCEPTANCE :: #config(NOKO_LAUNCH_ACCEPTANCE, false)

Reserve_Status :: enum u8 {
	Ok,
	Unsupported,
	Not_Activated,
	Invalid_Handle,
	Reentry,
	Invalid_State,
	Already_Reserved,
	Invalid_Limits,
	Cancelled,
	Revoked,
	Timeout,
	Clock,
	Allocation,
	Exhausted, // the generation counter is spent for good
	Launch_Failed,
}

// Monotonic marks of the last launch in nanoseconds, zero when not reached.
Launch_Timing :: struct {
	admit_ns:        i64,
	detect_ns:       i64, // a stop or release was detected
	invalidate_ns:   i64, // the channel was invalidated
	spawn_return_ns: i64,
	kill_ns:         i64,
	reap_ns:         i64, // exact reap of the child
	worker_done_ns:  i64,
	return_ns:       i64, // the owner returned
}

// Must be the first call of a host that may start the private helper. When
// handled is true the process is the helper, or a malformed private
// invocation, and must exit with code immediately.
host_entry :: proc() -> (handled: bool, code: c.int) {
	return native_host_entry()
}

// Reserves the one trust helper before the dial, under the effective HTTP
// limits the dial will see. Spawns nothing inside the dial later.
reserve :: proc(h: Handle, l: http.Limits) -> Reserve_Status {
	when !LAUNCH_ACCEPTANCE { return .Not_Activated }
	return reserve_guarded(h, l)
}

@(private)
reserve_guarded :: proc(h: Handle, l: http.Limits) -> Reserve_Status {
	when !NATIVE_SUPPORTED { return .Unsupported }
	st := state_of(rawptr(h))
	if st == nil { return .Invalid_Handle }
	if st.busy {
		st.facts.reentry = true
		return .Reentry
	}
	st.busy = true
	defer st.busy = false
	return native_reserve(st, l)
}

// Releases a reservation that was never claimed. False when none is held or
// the drain missed its bound.
unreserve :: proc(h: Handle) -> bool {
	st := state_of(rawptr(h))
	if st == nil { return false }
	if st.busy {
		st.facts.reentry = true
		return false
	}
	st.busy = true
	defer st.busy = false
	return native_unreserve(st)
}

// Continues bounded supervision of a launch that missed its drain bound. True
// when the slot is free again. A host calls it before shutdown.
supervise :: proc() -> bool {
	return native_supervise()
}

// Offline acceptance only. Runs the one exchange of a claimed reservation with
// synthetic DER through the production claim, framing, exchange and teardown.
acceptance_exchange :: proc(h: Handle, der: []u8) -> (Trust_Verdict, Reserve_Status) {
	when !LAUNCH_ACCEPTANCE { return .Failed, .Not_Activated }
	st := state_of(rawptr(h))
	if st == nil { return .Failed, .Invalid_Handle }
	if st.busy {
		st.facts.reentry = true
		return .Failed, .Reentry
	}
	st.busy = true
	defer st.busy = false
	return native_acceptance_exchange(st, der)
}

// Offline acceptance only. Stalls the exact live helper with SIGSTOP.
acceptance_stall_child :: proc() -> bool {
	when !LAUNCH_ACCEPTANCE { return false }
	return native_acceptance_stop_child()
}

// Offline acceptance only. Holds the worker for ms at a controlled point.
acceptance_hold :: proc(after_spawn: bool, ms: i64) {
	when LAUNCH_ACCEPTANCE { native_acceptance_barrier(after_spawn, ms) }
}

acceptance_timing :: proc() -> Launch_Timing {
	return native_timing()
}
