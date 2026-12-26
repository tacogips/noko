package runstore

// A test build observes the releases of one fixture and reports one of them as
// failed. The descriptor is always closed natively first, so no caller can skip,
// replace or repeat a close. Every other build carries an empty probe.

// The staged replay of replay_stage.py replaces this one line to fault a build
// that is not a test.
RELEASE_FAULTS :: ODIN_TEST

when RELEASE_FAULTS {
	// calls counts the releases; release fail_at (one based) is reported as
	// failed and zero fails none. lifetime: the fixture, which outlives every
	// owner and host whose probe points here. Releases run on one thread.
	Release_Count :: struct {calls, fail_at: int}
	Release_Probe :: struct {count: ^Release_Count}
} else {
	Release_Probe :: struct {}
}

// The outcome of a release that has already run. It can only turn a success
// into a failure.
release_result :: proc "contextless" (probe: Release_Probe, closed: bool) -> bool {
	when RELEASE_FAULTS {
		if probe.count != nil {
			probe.count.calls += 1
			if probe.count.calls == probe.count.fail_at {return false}
		}
	}
	return closed
}
