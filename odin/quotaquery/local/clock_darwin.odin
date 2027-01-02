#+build darwin
package quotalocal

import "core:sys/posix"
import q "../../agentquota"

@(private)
clock_ms :: proc(clock: posix.Clock) -> (u64, bool) {
	ts: posix.timespec
	if posix.clock_gettime(clock, &ts) != .OK ||
	   ts.tv_sec < 0 || ts.tv_nsec < 0 || ts.tv_nsec >= 1_000_000_000 {
		return 0, false
	}
	fraction := u64(ts.tv_nsec) / 1_000_000
	seconds := u64(ts.tv_sec)
	if seconds > (max(u64) - fraction) / 1000 {return 0, false}
	return seconds * 1000 + fraction, true
}

// Use the operating-system origin for pipe expiry and host deadlines.
monotonic_ms :: proc() -> (u64, bool) {
	return clock_ms(.MONOTONIC)
}

@(private)
sample_clock :: proc(_: rawptr) -> (u64, u64, bool) {
	mono, mono_ok := monotonic_ms()
	utc, utc_ok := clock_ms(.REALTIME)
	return mono, utc, mono_ok && utc_ok
}

// Does no I/O beyond a pair of clock samples and takes no locks.
system_clock :: proc() -> q.Clock {
	return {sample = sample_clock}
}
