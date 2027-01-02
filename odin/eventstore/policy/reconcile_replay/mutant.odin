package main

// Production decisions, or one defective stand-in selected at build time with
// -define:RECONCILE_MUTANT=NAME. The unmutated build forwards every call to the
// production policy procedures unchanged.
//
//   trust_absence        a missing final leaf alone grants a retry
//   ignore_owner         an issued row of a lost owner counts as uncertain and
//                        its open owner is ignored
//   ignore_revision      a stale revision is accepted by gate and reconcile
//   accept_wrong_sink    a request for another sink is accepted
//   accept_mismatch      an altered final leaf counts as verified evidence
//   issue_twice          deliver issues again from a blocked, awaiting or lost row
//   advance_past_quarantine  quarantine blocks neither delivery, ack nor receive

import policy ".."

MUTANT :: #config(RECONCILE_MUTANT, "")

decide_receive :: proc(position: i64, f: policy.Bound_Receive_Facts) -> policy.Bound_Receive_Verdict {
	facts := f
	when MUTANT == "advance_past_quarantine" {
		facts.quarantined = false
	}
	return policy.bound_receive_decide(position, facts)
}

decide_gate :: proc(f: policy.Gate_Facts) -> policy.Gate_Verdict {
	facts := f
	when MUTANT == "ignore_revision" {
		facts.revision_ok = true
	}
	when MUTANT == "accept_wrong_sink" {
		facts.sink_ok = true
	}
	when MUTANT == "advance_past_quarantine" {
		facts.quarantined = false
	}
	return policy.bound_gate(facts)
}

decide_deliver :: proc(f: policy.Deliver_Facts) -> policy.Deliver_Verdict {
	verdict := policy.deliver_decide(f)
	when MUTANT == "issue_twice" {
		if verdict == .Mark_Uncertain || verdict == .Blocked || verdict == .Awaiting_Ack {
			verdict = .Issue
		}
	}
	return verdict
}

decide_settle :: proc(a: policy.Attempt) -> policy.Settle {
	return policy.settle_attempt(a)
}

decide_ack :: proc(f: policy.Ack_Facts) -> policy.Ack_Verdict {
	facts := f
	when MUTANT == "accept_mismatch" {
		if facts.evidence == .Mismatch {
			facts.evidence = .Verified
		}
	}
	return policy.ack_decide(facts)
}

decide_zero :: proc(f: policy.History_Facts) -> bool {
	facts := f
	when MUTANT == "ignore_owner" {
		facts.open = 0
	}
	when MUTANT == "trust_absence" {
		return true
	}
	return policy.zero_effects(facts)
}

decide_reconcile :: proc(action: policy.Reconcile_Action, f: policy.Reconcile_Facts) -> policy.Reconcile_Verdict {
	facts := f
	when MUTANT == "ignore_owner" {
		if facts.phase == .Issued {
			facts.phase = .Uncertain
		}
	}
	when MUTANT == "ignore_revision" {
		facts.revision_ok = true
	}
	when MUTANT == "accept_wrong_sink" {
		facts.sink_ok = true
	}
	when MUTANT == "accept_mismatch" {
		if facts.evidence == .Mismatch {
			facts.evidence = .Verified
		}
	}
	return policy.reconcile_decide(action, facts)
}
