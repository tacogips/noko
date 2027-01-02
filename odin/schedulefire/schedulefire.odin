// Package schedulefire decides when one schedule fires and applies its overlap
// rule. It holds no clock, file, process or allocation: the host passes the
// time and the number of running runs and acts on the answer.
package schedulefire

import sch "../eventschedules"
import oc "../occurrence"

// Verification only. Production builds leave it empty.
MUTANT :: #config(SCHEDULES_MUTANT, "")
#assert(
	MUTANT == "" || MUTANT == "ignore_overlap" || MUTANT == "stuck_clock" || MUTANT == "queue_inclusive" ||
	MUTANT == "newest_first",
)

// Waiting occurrences of one schedule. A larger configured cap is clamped.
QUEUE_MAX :: 16

Spec :: struct {
	schedule: oc.Schedule,
	rule:     oc.Resolved,
}

// What the host does now. Nothing else changes outside State.
Act :: enum u8 {
	None,
	Fire, // hand the returned second over, then call settle
	Cancel, // stop the running runs of this schedule and call tick again
}

// One admitted occurrence at a time is current until settle. Plain data.
State :: struct {
	last_checked: i64, // every second up to here is decided
	next:         i64, // least match after last_checked, when has_next
	current:      i64, // when has_current
	queue:        [QUEUE_MAX]i64, // oldest first
	queued:       int,
	skipped:      u64,
	has_next:     bool,
	has_current:  bool,
	blocked:      bool, // current was offered and found no free slot
}

// Zero in max_queued means the default of one. clamped reports a lower bound
// than configured.
spec_make :: proc "contextless" (schedule: oc.Schedule, policy: oc.Policy, cap: u32) -> (spec: Spec, clamped: bool) {
	spec = {schedule = schedule, rule = {policy = policy}}
	#partial switch policy {
	case .Queue:
		wanted := cap if cap != 0 else 1
		clamped = wanted > QUEUE_MAX
		spec.rule.max_queued = min(wanted, QUEUE_MAX)
	case .Concurrent:
		spec.rule.max_concurrent = cap
	}
	return spec, clamped
}

// Nothing at or before last_checked ever fires.
init :: proc "contextless" (spec: ^Spec, last_checked: i64) -> State {
	s := State{last_checked = last_checked}
	advance(&s, spec, last_checked)
	return s
}

@(private)
advance :: proc "contextless" (s: ^State, spec: ^Spec, now: i64) {
	when MUTANT != "stuck_clock" {
		s.last_checked = max(s.last_checked, now)
	}
	second, found, ok := sch.next_fire(spec.schedule, false, s.last_checked)
	s.next, s.has_next = second, found && ok
}

// The latest match in (last_checked, now], at most MAX_AGE_SECONDS old.
@(private)
latest_due :: proc(s: ^State, spec: ^Spec, now: i64) -> (second: i64, found: bool) {
	work: oc.Work
	at, hit, err := oc.previous_occurrence(&spec.schedule, {}, {secs = now, nanos = 1}, &work)
	if err != .None || !hit || at <= s.last_checked || at < now - oc.MAX_AGE_SECONDS {
		return 0, false
	}
	return at, true
}

@(private)
promote :: proc "contextless" (s: ^State, active: u32) {
	if s.has_current || s.queued == 0 || active != 0 {
		return
	}
	s.current, s.has_current, s.blocked = s.queue[0], true, false
	for i in 1 ..< s.queued {
		s.queue[i - 1] = s.queue[i]
	}
	s.queued -= 1
}

// One pass. active is the number of running runs of this schedule and room is
// true when the host has a free run slot.
tick :: proc(s: ^State, spec: ^Spec, now: i64, active: u32, room: bool) -> (act: Act, second: i64) {
	when MUTANT != "newest_first" {
		promote(s, active)
	}
	if s.has_next && now >= s.next {
		at, due := latest_due(s, spec, now)
		advance(s, spec, now)
		if due {
			admit(s, spec, at, active)
		}
	}
	when MUTANT == "newest_first" {
		promote(s, active)
	}
	if !s.has_current {
		return .None, 0
	}
	if s.blocked {
		return (.Fire if room else .None), s.current
	}
	if spec.rule.policy == .Cancel_Running && active > 0 {
		return .Cancel, s.current
	}
	return .Fire, s.current
}

@(private)
admit :: proc "contextless" (s: ^State, spec: ^Spec, at: i64, active: u32) {
	busy := active + (1 if s.has_current else 0)
	when MUTANT == "ignore_overlap" {
		busy = 0
	}
	rule := spec.rule
	when MUTANT == "queue_inclusive" {
		rule.max_queued += 1
	}
	decision, _ := oc.admit(rule, {active = busy, queued = u32(s.queued)})
	switch decision {
	case .Start, .Cancel_And_Start:
		// A newer occurrence replaces one that never got a slot.
		if s.has_current {
			s.skipped += 1
		}
		s.current, s.has_current, s.blocked = at, true, false
	case .Enqueue:
		if s.queued < QUEUE_MAX {
			s.queue[s.queued] = at
			s.queued += 1
		} else {
			s.skipped += 1
		}
	case .Skip, .Reject_Full:
		s.skipped += 1
	}
}

// The host offered current. busy means that a rule found no free slot, so the
// same occurrence is offered again. Under skip, an occurrence that fell due
// while the host was occupied by this one is skipped.
settle :: proc(s: ^State, spec: ^Spec, now: i64, busy: bool) {
	if busy {
		s.blocked = true
		return
	}
	s.has_current, s.blocked = false, false
	if spec.rule.policy == .Skip && s.has_next && now >= s.next {
		advance(s, spec, now)
		s.skipped += 1
	}
}
