package main

// The decisions of the runner. An empty CLAIM_MUTANT keeps production. Each
// named mutant breaks exactly one rule and a correct trace must then diverge.

import policy "../../../odin/eventstore/policy"

CLAIM_MUTANT :: #config(CLAIM_MUTANT, "")

#assert(CLAIM_MUTANT == "" || CLAIM_MUTANT == "drop_fence" || CLAIM_MUTANT == "key_by_revision" || CLAIM_MUTANT == "retry_lost_ack" || CLAIM_MUTANT == "accept_equality" || CLAIM_MUTANT == "hide_loser" || CLAIM_MUTANT == "local_fallback")

hidden :: proc(v: policy.Claim_Verdict) -> policy.Claim_Verdict {
	when CLAIM_MUTANT == "hide_loser" {
		if v == .Superseded || v == .Skipped_Won || v == .Skipped_Expired {
			return .Invalid
		}
	}
	return v
}

decide_replay :: proc(found, same: bool) -> policy.Claim_Replay {
	when CLAIM_MUTANT == "retry_lost_ack" {
		if found && same {
			return .Fresh
		}
	}
	return policy.claim_replay_decide(found, same)
}

decide_won :: proc(winner_revision, current_revision, occ: int) -> bool {
	when CLAIM_MUTANT == "key_by_revision" {
		if winner_revision != current_revision {
			return false
		}
	}
	return policy.claim_same_key("routine", OCCURRENCES[occ], "routine", OCCURRENCES[occ])
}

decide_enqueue :: proc(facts: policy.Enqueue_Facts) -> policy.Claim_Verdict {
	f := facts
	when CLAIM_MUTANT == "drop_fence" {
		f.generation = f.current
	}
	when CLAIM_MUTANT == "accept_equality" {
		f.deadline += 1
	}
	return hidden(policy.enqueue_decide(f))
}

decide_transfer :: proc(facts: policy.Transfer_Facts) -> policy.Claim_Verdict {
	return hidden(policy.transfer_decide(facts))
}

decide_dispatch :: proc(facts: policy.Dispatch_Facts) -> policy.Claim_Verdict {
	f := facts
	when CLAIM_MUTANT == "drop_fence" {
		f.generation = f.current
		if f.state == .Superseded {
			f.state = .Queued
		}
	}
	when CLAIM_MUTANT == "accept_equality" {
		f.deadline += 1
	}
	when CLAIM_MUTANT == "local_fallback" {
		f.route = .Local
	}
	return hidden(policy.dispatch_decide(f))
}
