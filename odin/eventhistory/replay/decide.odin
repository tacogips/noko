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

request :: proc(s: ^State, op, status: string, limit: int) {
	s.obs = initial()
	s.obs.phase, s.obs.op, s.obs.status, s.obs.limit = "admitted", op, status, limit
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
	case: refuse(s, "missing")
	}
}

total :: proc(s: ^State) -> int {
	return s.obs.op == "list" ? s.data.nrec : s.data.nrep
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
	if !policy.publishable(true, s.obs.stable, false) {
		refuse(s, "changed")
		return
	}
	s.obs.phase = "published"
	s.obs.vis = s.obs.op == "list" ? s.obs.out : s.obs.ids
}
