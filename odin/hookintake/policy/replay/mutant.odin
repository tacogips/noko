package main

// Production decisions, or one defective stand-in selected at build time with
// -define:HOOK_MUTANT=NAME. The unmutated build forwards every call to the
// production policy procedures unchanged.
//
//   bypass_scope             the gate ignores the instance, source and scope facts
//   admit_stale              the gate ignores the freshness fact
//   reserve_before_commit    a crash before the commit still applies the effects
//   duplicate_alias          an alias allocates a second pending outcome
//   advance_on_dead_letter   a dead letter moves the delivery cursor
//   ignore_cancellation      the gate and the locked decision ignore cancellation
//   ignore_key_quota         the key quota is never reached
//   conflict_as_duplicate    changed content is treated as an exact retry
//   accept_ahead             an ahead checkpoint is treated as equal

import policy ".."

MUTANT :: #config(HOOK_MUTANT, "")

decide_gate :: proc(f: policy.Request_Facts) -> policy.Gate_Verdict {
	facts := f
	when MUTANT == "bypass_scope" {
		facts.instance_ok, facts.source_ok, facts.scope_ok = true, true, true
	}
	when MUTANT == "admit_stale" {
		facts.fresh = true
	}
	when MUTANT == "ignore_cancellation" {
		facts.cancelled = false
	}
	return policy.gate_decide(facts)
}

decide_admit :: proc(f: policy.Admit_Facts) -> policy.Admit_Verdict {
	facts := f
	when MUTANT == "ignore_cancellation" {
		facts.cancelled = false
	}
	when MUTANT == "ignore_key_quota" {
		facts.key_quota = 1 << 40
	}
	when MUTANT == "conflict_as_duplicate" {
		facts.replay_same = facts.replay_found
		facts.relay_same = facts.relay_found
	}
	return policy.admit_decide(facts)
}

// The effect the store would write for this verdict. A crash before the
// commit writes nothing. The mutants break that or the effect counts.
decide_effects :: proc(v: policy.Admit_Verdict, crash: int) -> policy.Effects {
	e := policy.admit_effects(v)
	when MUTANT != "reserve_before_commit" {
		if crash == 1 {
			e = {}
		}
	}
	when MUTANT == "duplicate_alias" {
		if v == .Alias || v == .Alias_Dead {
			e = {new_keys = 1, new_outcomes = 1, new_pending = 1}
		}
	}
	when MUTANT == "advance_on_dead_letter" {
		if v == .Dead_Letter {
			e.cursor_moves = 1
		}
	}
	return e
}

decide_checkpoint :: proc(stored, contiguous, highest: i64) -> policy.Checkpoint {
	c := policy.checkpoint_decide(stored, contiguous, highest)
	when MUTANT == "accept_ahead" {
		if c == .Ahead {
			c = .Equal
		}
	}
	return c
}
