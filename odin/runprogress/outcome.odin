package runprogress

import fr "../flowrun"
import rc "../recovery"

// Scalar copy of the adapter step outcome. The host fills it by value. No
// text, credential or raw event crosses this boundary. The classes come from
// flowrun, which owns the adapter reason mapping.
Reason_Class :: fr.Reason_Class
Cleanup_Class :: fr.Cleanup_Class

Scalars :: struct {
	reason: Reason_Class,
	cleanup: Cleanup_Class,
	unknown_outcome: bool,
	turn_ran: bool,
	terminal_receipt: bool, // definitive protocol receipt covering the request
}

Mapped :: struct {
	outcome: rc.Outcome,
	effects: rc.Effects_State,
}

// Total closed mapping. Anything unmapped is Internal with Unknown effects.
// Provider refusal maps to Refused, which recovery reports as Provider_Overflow.
map_outcome :: proc(s: Scalars) -> Mapped {
	m: Mapped
	switch s.reason {
	case .Completed: m.outcome = .Success
	case .Cancelled: m.outcome = .Cancelled
	case .Timed_Out: m.outcome = .Timeout
	case .Provider_Refused: m.outcome = .Refused
	case .Failed: m.outcome = .Failed
	case .Other: m.outcome = .Internal
	case: m.outcome = .Internal
	}
	cleanup_done := s.cleanup == .Unnecessary || s.cleanup == .Succeeded
	known := u8(s.reason) <= u8(max(Reason_Class)) && u8(s.cleanup) <= u8(max(Cleanup_Class))
	if known && cleanup_done && !s.unknown_outcome && s.terminal_receipt {
		m.effects = .None_Outstanding
	} else {
		m.effects = .Unknown
	}
	return m
}

// Scalars for one joined job. A job that never ran the adapter has no
// evidence, so it is Other with unknown effects.
job_scalars :: proc(j: fr.Job_Scalars) -> Scalars {
	if !j.valid {
		return Scalars{reason = .Other, cleanup = .Unobserved, unknown_outcome = true}
	}
	return Scalars {
		reason = j.reason,
		cleanup = j.cleanup,
		// A tool that ran leaves work outstanding, so a stopped turn is never replaced.
		unknown_outcome = j.unknown_outcome || j.tools_ran,
		turn_ran = j.turn_ran,
		terminal_receipt = j.turn_completed,
	}
}

// The one mapping runhost uses after the physical join.
map_job :: proc(j: fr.Job_Scalars) -> Mapped {
	return map_outcome(job_scalars(j))
}
