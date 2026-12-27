package main

// Transitions built on the public production policy, or with one defective
// stand-in selected by -define:EVENTHISTORY_MUTANT=NAME.
//
//   truncate_before_filter  the window is filled before the status filter
//   first_match             a full window ignores later matches
//   forward_order           the list is published oldest first
//   early_publish           rows are visible while scanning
//   reversed_tie            equal creation times order by the older rowid
//   wrong_no_effect         no_effect is reported as dispatch_started
//   first_window             exact selection never sees records past the first
//   partial_publication      exact selection publishes a candidate mid-scan
//   off_by_one              one row more than the limit is kept

import policy "../policy"

MUTANT :: #config(EVENTHISTORY_MUTANT, "")

Window_State :: struct {
	window: policy.Window,
	ring:   [CAP]int,
	match:  [CAP]bool,
}

refuse :: proc(s: ^State, why: string) {
	o := &s.obs
	o.phase, o.err = "refused", why
	o.window, o.out, o.ids, o.vis = {}, {}, {}, {}
	o.nstates, o.states = 0, {}
}

capacity :: proc(limit: int) -> int {
	rows := limit
	when MUTANT == "off_by_one" {
		rows += 1
	}
	return rows
}

request :: proc(s: ^State, op, status: string, limit: int, wanted: string) {
	s.obs = initial()
	s.obs.phase, s.obs.op, s.obs.status, s.obs.limit, s.obs.wanted = "admitted", op, status, limit, wanted
	s.win = {}
	if !policy.limit_ok(limit) {
		refuse(s, "limit")
		return
	}
	if _, ok := policy.status_of(status); !ok && status != "any" {
		refuse(s, "status")
		return
	}
	s.win.window, _ = policy.window_init(capacity(limit))
}

begin :: proc(s: ^State) {
	switch {
	case s.data.present: s.obs.phase = "scanning"
	case s.obs.op == "list": s.obs.phase = "complete"
	case s.obs.op == "exact": refuse(s, "not_found")
	case: refuse(s, "missing")
	}
}

total :: proc(s: ^State) -> int {
	return s.obs.op == "replies" ? s.data.nrep : s.data.nrec
}

// The retained matches, oldest first.
retained :: proc(s: ^State) -> (ids: Ids) {
	w := &s.win
	for i := w.window.count - 1; i >= 0; i -= 1 {
		slot := policy.window_newest(w.window, i)
		if w.match[slot] {
			ids.v[ids.n] = w.ring[slot]
			ids.n += 1
		}
	}
	return
}

scan_entry :: proc(s: ^State, e: Entry) {
	if !e.sound {
		refuse(s, "invalid")
		return
	}
	s.obs.cursor += 1
	status, _ := policy.status_of(s.obs.status)
	kind, _ := policy.kind_of(e.kind)
	wanted := policy.matches(status, kind)
	push := wanted
	when MUTANT == "truncate_before_filter" {
		push = true
	}
	when MUTANT == "first_match" {
		if s.win.window.count == s.win.window.capacity {
			push = false
		}
	}
	if push {
		slot := policy.window_push(&s.win.window)
		s.win.ring[slot] = e.id
		s.win.match[slot] = wanted
	}
	s.obs.window = retained(s)
	when MUTANT == "early_publish" {
		s.obs.vis = s.obs.window
	}
}

receipt_key :: proc(e: Entry) -> policy.Receipt_Key {
	return {e.source, e.event, e.rule}
}

scan_exact :: proc(s: ^State, e: Entry) {
	if !e.sound {
		refuse(s, "invalid")
		return
	}
	o := &s.obs
	prior: policy.Receipt_Key
	has_prior := o.window.n != 0
	if has_prior {
		prior = receipt_key(s.data.records[o.window.v[0] - 1])
	}
	when MUTANT == "first_window" {
		if o.cursor >= 1 {
			o.cursor += 1
			return
		}
	}
	switch policy.exact_select(o.wanted, e.rid, receipt_key(e), e.envelope_event, prior, has_prior) {
	case .Invalid:
		refuse(s, "invalid")
		return
	case .Conflict:
		refuse(s, "conflict")
		return
	case .Ignore:
	case .Retain:
		slot := policy.window_push(&s.win.window)
		s.win.ring[slot], s.win.match[slot] = e.id, true
	}
	o.cursor += 1
	o.window = retained(s)
	// Use the actual phase at the release boundary. The mutant lies about
	// completion while scanning so the private candidate becomes visible.
	if exact_decision(s) == .Release {
		o.vis = o.window
	}
}

exact_decision :: proc(s: ^State) -> policy.Exact_Finish {
	complete := s.obs.phase == "complete"
	when MUTANT == "partial_publication" {
		complete = complete || s.obs.phase == "scanning"
	}
	ready := policy.publishable(complete, s.obs.stable, s.obs.err != "none")
	return policy.exact_finish(ready, s.obs.window.n != 0)
}

key_of :: proc(r: Reply) -> policy.Key {
	rowid := i64(r.rowid)
	when MUTANT == "reversed_tie" {
		rowid = -rowid
	}
	return policy.Key{i64(r.created), rowid}
}

state_of :: proc(outcome: string) -> string {
	when MUTANT == "wrong_no_effect" {
		if outcome == "no_effect" {
			return "dispatch_started"
		}
	}
	return policy.summary_state(outcome)
}

scan_reply :: proc(s: ^State, r: Reply) {
	if !r.sound {
		refuse(s, "invalid")
		return
	}
	o := &s.obs
	o.cursor += 1
	at := 0
	for at < o.ids.n && policy.precedes(key_of(s.data.replies[o.ids.v[at] - 1]), key_of(r)) {
		at += 1
	}
	next_ids: Ids
	for i in 0 ..< o.ids.n + 1 {
		if next_ids.n >= capacity(o.limit) {break}
		id := i < at ? o.ids.v[i] : i == at ? r.id : o.ids.v[i - 1]
		next_ids.v[next_ids.n] = id
		next_ids.n += 1
	}
	o.ids = next_ids
	o.nstates, o.states = next_ids.n, {}
	for i in 0 ..< next_ids.n {
		o.states[i] = state_of(s.data.replies[next_ids.v[i] - 1].outcome)
	}
}

finish :: proc(s: ^State) {
	s.obs.phase = "complete"
	out: Ids
	w := &s.win
	for i in 0 ..< w.window.count {
		index := i
		when MUTANT == "forward_order" {
			index = w.window.count - 1 - i
		}
		slot := policy.window_newest(w.window, index)
		if w.match[slot] {
			out.v[out.n] = w.ring[slot]
			out.n += 1
		}
	}
	s.obs.out = out
}

publish :: proc(s: ^State) {
	if s.obs.op == "exact" {
		switch exact_decision(s) {
		case .Refuse: refuse(s, "changed")
		case .Miss: refuse(s, "not_found")
		case .Release:
			s.obs.phase = "published"
			s.obs.vis = s.obs.out
		}
		return
	}
	if !policy.publishable(true, s.obs.stable, false) {
		refuse(s, "changed")
		return
	}
	s.obs.phase = "published"
	s.obs.vis = s.obs.op == "list" ? s.obs.out : s.obs.ids
}
