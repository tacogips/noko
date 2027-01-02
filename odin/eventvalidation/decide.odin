// Pure decisions of `noko events validate`.
//
// The host passes plain facts and ordered outcomes. Nothing here reads a path,
// a handle, a clock or the environment, and no transition authorizes a write or
// a launch. An out of order call ends in failure. See
// docs/migration/noko-event-rule-validation.md and proofs/EventValidation.lean.
package eventvalidation

// Settled means the verdict is final and not yet published.
Phase :: enum u8 {
	Start,
	Parsed,
	Scoped, // waiting for scope authority
	Authorized,
	Reading,
	Settled,
	Published,
}

Verdict :: enum u8 {
	Pending,
	Success,
	Diagnostics,
	Usage,
	Failure,
}

// The zero value fails closed.
Config_Status :: enum u8 {
	Failed, // the host could not produce a decision
	Rejected, // the report already holds diagnostics
	Clean,
}

Resolution :: enum u8 {
	Unresolved,
	Live,
	Absent,
	Deactivated,
	Refused,
}

Miss :: enum u8 {
	None,
	Unknown_Workflow,
	Deactivated,
	Not_Admitted,
}

Machine :: struct {
	phase:    Phase,
	verdict:  Verdict,
	rules:    int,
	consumed: int,
	misses:   int,
}

// Every refused transition lands here. A settled failure stays a failure.
fail :: proc "contextless" (m: ^Machine) {
	m.phase = .Settled
	m.verdict = .Failure
}

@(private)
settle :: proc "contextless" (m: ^Machine, verdict: Verdict) {
	m.phase = .Settled
	m.verdict = verdict
}

parse :: proc "contextless" (m: ^Machine, ok: bool) {
	switch {
	case m.phase != .Start:
		fail(m)
	case ok:
		m.phase = .Parsed
	case:
		settle(m, .Usage)
	}
}

// rules is meaningful only for a clean configuration.
load :: proc "contextless" (m: ^Machine, status: Config_Status, rules: int) {
	if m.phase != .Parsed || status == .Failed || rules < 0 {
		fail(m)
		return
	}
	switch {
	case status == .Rejected:
		settle(m, .Diagnostics)
	case rules == 0:
		settle(m, .Success)
	case:
		m.rules = rules
		m.phase = .Scoped
	}
}

// True only when the host may now open the catalog.
authorize :: proc "contextless" (m: ^Machine, admitted: bool) -> (lookup: bool) {
	if m.phase != .Scoped || !admitted {
		fail(m)
		return false
	}
	m.phase = .Authorized
	return true
}

open :: proc "contextless" (m: ^Machine, ok: bool) {
	if m.phase != .Authorized || !ok {
		fail(m)
		return
	}
	m.phase = .Reading
}

// Consumes exactly the next expected ordinal.
resolve :: proc "contextless" (m: ^Machine, ordinal: int, resolution: Resolution) -> Miss {
	if m.phase != .Reading || ordinal != m.consumed || ordinal >= m.rules || resolution == .Unresolved {
		fail(m)
		return .None
	}
	m.consumed += 1
	miss: Miss
	switch resolution {
	case .Unresolved, .Live:
		return .None
	case .Absent:
		miss = .Unknown_Workflow
	case .Deactivated:
		miss = .Deactivated
	case .Refused:
		miss = .Not_Admitted
	}
	m.misses += 1
	return miss
}

close :: proc "contextless" (m: ^Machine, ok: bool) {
	if m.phase != .Reading || !ok || m.consumed != m.rules {
		fail(m)
		return
	}
	settle(m, .Success if m.misses == 0 else .Diagnostics)
}

exit_code :: proc "contextless" (verdict: Verdict) -> int {
	switch verdict {
	case .Success:
		return 0
	case .Usage:
		return 2
	case .Pending, .Diagnostics, .Failure:
		return 1
	}
	return 1
}

// True when the report may be written to stdout.
publishable :: proc "contextless" (m: Machine) -> bool {
	return m.phase == .Settled && (m.verdict == .Success || m.verdict == .Diagnostics)
}

// written is the result of writing the whole report. A short write of a report
// is a failure. Returns the process exit status.
publish :: proc "contextless" (m: ^Machine, written: bool) -> int {
	if m.phase != .Settled {
		fail(m)
		return 1
	}
	if !written && publishable(m^) {
		m.verdict = .Failure
	}
	m.phase = .Published
	return exit_code(m.verdict)
}

reset :: proc "contextless" (m: ^Machine) {
	m^ = {}
}
