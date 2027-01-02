#+test
package runprogress

import fr "../flowrun"
import rc "../recovery"
import "core:testing"

@(private = "file")
clean_done :: proc() -> fr.Job_Scalars {
	return fr.Job_Scalars{valid = true, reason = .Completed, cleanup = .Succeeded, turn_ran = true, turn_completed = true}
}

@(test)
job_completion_with_a_terminal_receipt_leaves_nothing_outstanding :: proc(t: ^testing.T) {
	m := map_job(clean_done())
	testing.expect_value(t, m.outcome, rc.Outcome.Success)
	testing.expect_value(t, m.effects, rc.Effects_State.None_Outstanding)
}

@(test)
provider_overflow_maps_to_refused :: proc(t: ^testing.T) {
	s := clean_done()
	s.reason = .Provider_Refused
	testing.expect_value(t, map_job(s), Mapped{.Refused, .None_Outstanding})
	// Refusal without a receipt or with unknown outcome is still Unknown.
	s.turn_completed = false
	testing.expect_value(t, map_job(s), Mapped{.Refused, .Unknown})
	s = clean_done()
	s.reason = .Provider_Refused
	s.unknown_outcome = true
	testing.expect_value(t, map_job(s), Mapped{.Refused, .Unknown})
}

@(test)
uncertain_turns_map_to_unknown_effects :: proc(t: ^testing.T) {
	s := clean_done()
	s.turn_completed = false
	s.reason = .Failed
	testing.expect_value(t, map_job(s), Mapped{.Failed, .Unknown})
	s = clean_done()
	s.unknown_outcome = true
	testing.expect_value(t, map_job(s).effects, rc.Effects_State.Unknown)
	for c in ([]fr.Cleanup_Class{.Unobserved, .Failed}) {
		s = clean_done()
		s.cleanup = c
		testing.expect_value(t, map_job(s).effects, rc.Effects_State.Unknown)
	}
	s = fr.Job_Scalars{valid = true, reason = .Timed_Out, cleanup = .Succeeded, turn_ran = true}
	testing.expect_value(t, map_job(s), Mapped{.Timeout, .Unknown})
	s.reason = .Cancelled
	testing.expect_value(t, map_job(s), Mapped{.Cancelled, .Unknown})
}

@(test)
mapping_is_total_over_every_class :: proc(t: ^testing.T) {
	for r in fr.Reason_Class {
		for c in fr.Cleanup_Class {
			s := fr.Job_Scalars{valid = true, reason = r, cleanup = c, turn_completed = true}
			m := map_job(s)
			if m.effects == .None_Outstanding {
				testing.expect(t, c == .Unnecessary || c == .Succeeded)
			}
			testing.expect(t, m.outcome != .None)
		}
	}
	bad := fr.Job_Scalars{valid = true, reason = fr.Reason_Class(250), cleanup = fr.Cleanup_Class(9), turn_completed = true}
	testing.expect_value(t, map_job(bad), Mapped{.Internal, .Unknown})
}

@(test)
a_job_that_never_ran_the_adapter_is_unknown :: proc(t: ^testing.T) {
	testing.expect_value(t, map_job({}), Mapped{.Internal, .Unknown})
	// Scalars without the valid flag are ignored whatever else they say.
	s := clean_done()
	s.valid = false
	testing.expect_value(t, map_job(s), Mapped{.Internal, .Unknown})
}
