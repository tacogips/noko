#+test
package taskcommand

import "core:testing"

@(test)
successor_admission_requires_exact_facts_and_headroom :: proc(t: ^testing.T) {
	valid := Successor_Facts{
		scheduled = true, consistent = true, predecessor_verified = true, answer_verified = true,
		host_matches = true, source_unspent = true, nonce_unspent = true, grant_verified = true,
		dependencies_met = true, local_placement = true, guard_supported = true,
		version = 4, expected_version = 4, fence = 2, expected_fence = 2, prefix_visits = 2, suffix_visits = 1,
	}
	testing.expect_value(t, decide_successor({}).refusal, Successor_Refusal.Unverified)
	testing.expect_value(t, decide_successor(valid), Successor_Advance{.None, 5, 3})
	cases := [?]Successor_Refusal{.Grant, .Spent, .Spent, .Host, .Answer, .Version, .Counter, .Busy, .Cancelled, .Policy, .Budget}
	for refusal, i in cases {
		changed := valid
		switch i {
		case 0: changed.grant_verified = false
		case 1: changed.source_unspent = false
		case 2: changed.nonce_unspent = false
		case 3: changed.host_matches = false
		case 4: changed.answer_verified = false
		case 5: changed.expected_fence += 1
		case 6: changed.version, changed.expected_version = MAX_COUNTER - 1, MAX_COUNTER - 1
		case 7: changed.busy = true
		case 8: changed.cancel_pending = true
		case 9: changed.guard_supported = false
		case 10: changed.suffix_visits = max(int)
		}
		testing.expect_value(t, decide_successor(changed), Successor_Advance{refusal, changed.version, changed.fence})
	}
	valid.suffix_visits = MAX_STEP_VISITS - valid.prefix_visits
	testing.expect_value(t, decide_successor(valid).refusal, Successor_Refusal.None)
	valid.suffix_visits += 1
	testing.expect_value(t, decide_successor(valid).refusal, Successor_Refusal.Budget)
}
