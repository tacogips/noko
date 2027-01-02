#+test
#+build darwin
package runhost

// Driver-only cut names and scripted clock decisions. These run only with
// -define:RUNHOST_DRIVER=true (mise run verify:progress-cuts).

import rs "../runstate"
import "core:testing"

// The tests below vanish from a release build, so the imports need a use there.
@(private = "file")
cuts_test_import_anchor :: proc() {
	_ = rs.Outcome.Success
	_ = testing.expect
}

when RUNHOST_DRIVER {

	@(test)
	cut_op_names_cover_every_operation :: proc(t: ^testing.T) {
		expected := [rs.Operation]string {
			.Reserve = "reserve",
			.Dispatch = "dispatch",
			.Progress = "progress",
			.Complete = "complete",
			.Stop = "stop",
			.Poll = "poll",
			.Recover = "recover",
			.Park = "park",
			.Answer_True = "answer",
			.Answer_False = "answer",
			.Reconcile = "reconcile",
			.Loss = "loss",
			.Replace_Reserve = "replace",
			.Prompt_Reject = "prompt_reject",
			.Prompt_Retry = "prompt_retry",
			.Watch_Meta = "watch_meta",
		}
		for op in rs.Operation {
			testing.expect_value(t, cut_op_name(op), expected[op])
			testing.expect(t, cut_op_valid(expected[op]))
		}
		testing.expect(t, cut_op_valid("-"))
		for bad in ([?]string{"", "Reserve", "replace_reserve", "answer_true", "bogus", "--"}) {
			testing.expect(t, !cut_op_valid(bad), bad)
		}
	}

	@(test)
	cut_clock_apply_handles_every_binding_state :: proc(t: ^testing.T) {
		header: rs.Header
		header.start_ms = 1000

		absent := Cut_State{wall = 5, elapsed = 7}
		ms, ok, handled, fail := cut_clock_apply(&absent, header, .Absent)
		testing.expect(t, ms == 0 && !ok && !handled && !fail && !absent.origin_set)

		invalid := Cut_State{wall = 5, elapsed = 7}
		ms, ok, handled, fail = cut_clock_apply(&invalid, header, .Invalid)
		testing.expect(t, ms == 0 && !ok && handled && fail && !invalid.origin_set)

		valid := Cut_State{wall = 5, elapsed = 7}
		ms, ok, handled, fail = cut_clock_apply(&valid, header, .Valid)
		testing.expect(t, ms == 1007 && ok && handled && !fail && valid.origin_set)

		// A zero start is latched once and never replaced by a later binding.
		zero := Cut_State{wall = 3}
		header.start_ms = 0
		ms, ok, _, _ = cut_clock_apply(&zero, header, .Valid)
		testing.expect(t, ms == 3 && ok && zero.origin_set)
		header.start_ms = 1000
		ms, ok, _, fail = cut_clock_apply(&zero, header, .Invalid)
		testing.expect(t, ms == 3 && ok && !fail)

		over := Cut_State{wall = 2}
		header.start_ms = max(u64) - 1
		ms, ok, handled, fail = cut_clock_apply(&over, header, .Valid)
		testing.expect(t, ms == 0 && !ok && handled && !fail)
	}

	@(test)
	cut_origin_before_never_invents_a_start :: proc(t: ^testing.T) {
		start, ok := cut_origin_before(1000, 400)
		testing.expect(t, ok && start == 600)
		start, ok = cut_origin_before(1000, 999)
		testing.expect(t, ok && start == 1)
		// Zero is the lost clock value, and an earlier reading would wrap.
		for back in ([?]u64{1000, 1001, max(u64)}) {
			start, ok = cut_origin_before(1000, back)
			testing.expect(t, !ok && start == 0)
		}
	}
}
