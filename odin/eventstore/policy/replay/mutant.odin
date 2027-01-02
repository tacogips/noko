package main

// Production decisions, or one defective stand-in selected at build time with
// -define:LEDGER_MUTANT=NAME. The unmutated build forwards every call to the
// production policy procedures unchanged.
//
//   wrong_token_ack     ack ignores the token and cursor authority
//   premature_cursor    receive moves the committed cursor to the new position
//   allow_overlap       receive ignores the unsettled row of the source
//   uncertain_reissue   deliver issues again from an uncertain or lost-owner row
//   unchecked_evidence  ack accepts missing or altered sink evidence

import policy ".."

MUTANT :: #config(LEDGER_MUTANT, "")

decide_receive :: proc(position: i64, f: policy.Receive_Facts) -> policy.Receive_Verdict {
	facts := f
	when MUTANT == "allow_overlap" {
		facts.unsettled = false
	}
	return policy.receive_decide(position, facts)
}

decide_deliver :: proc(f: policy.Deliver_Facts) -> policy.Deliver_Verdict {
	verdict := policy.deliver_decide(f)
	when MUTANT == "uncertain_reissue" {
		if verdict == .Mark_Uncertain || verdict == .Blocked {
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
	when MUTANT == "wrong_token_ack" {
		facts.authorized = true
	}
	when MUTANT == "unchecked_evidence" {
		if facts.phase == .Issued || facts.phase == .Uncertain {
			facts.evidence = .Verified
		}
	}
	return policy.ack_decide(facts)
}

// The committed cursor after an accepted receive. Receipts alone move it.
cursor_after_receive :: proc(cursor, position: int) -> int {
	out := cursor
	when MUTANT == "premature_cursor" {
		out = position
	}
	return out
}
