package main

// Production decisions, or one defective stand-in selected at build time with
// -define:SCHEDULES_MUTANT=NAME. The unmutated build forwards every call.
//
//   inclusive_now       the observation second is a candidate
//   exclusive_horizon   a candidate exactly at the horizon is refused
//   wrong_day_logic     two restricted day fields need both to match
//   reordered_rows      rows come out in reverse source order
//   wrong_id            a lookup of one cron id reaches the other
//   stale_acceptance    an intervening edit is overwritten
//   false_sync_success  a failed directory sync reports durability

import oc "../../occurrence"
import es ".."

MUTANT :: #config(SCHEDULES_MUTANT, "")

following_second :: proc(schedule: oc.Schedule, now: i64) -> (i64, bool, bool) {
	at := now
	when MUTANT == "inclusive_now" {
		at -= 1
	}
	return es.next_fire(schedule, false, at)
}

horizon_holds :: proc(now, candidate: i64) -> bool {
	holds := es.within_horizon(now, candidate)
	when MUTANT == "exclusive_horizon" {
		holds = holds && candidate - now < es.HORIZON
	}
	return holds
}

day_holds :: proc(dom_restricted, dow_restricted, dom, dow: bool) -> bool {
	when MUTANT == "wrong_day_logic" {
		if dom_restricted && dow_restricted {
			return dom && dow
		}
	}
	return es.day_selected(true, dom_restricted, dow_restricted, dom, dow)
}

row_position :: proc(k, n: int) -> int {
	at := k
	when MUTANT == "reordered_rows" {
		at = n - 1 - k
	}
	return at
}

mapped_id :: proc(id: string) -> string {
	when MUTANT == "wrong_id" {
		if id == "a" {
			return "b"
		}
	}
	return id
}

current_snapshot :: proc(owned, same_bytes: bool) -> bool {
	same := same_bytes
	when MUTANT == "stale_acceptance" {
		same = true
	}
	return es.snapshot_current(true, true, owned, same)
}

directory_outcome :: proc(synced: bool) -> es.Commit {
	ok := synced
	when MUTANT == "false_sync_success" {
		ok = true
	}
	return es.commit_outcome(true, ok)
}
