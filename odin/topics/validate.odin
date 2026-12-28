package topics

import wb "../workboard"

// Full structural check of a state, used on every decoded image. Nothing is
// indexed or compared before topic_valid has accepted the identifier.
state_valid :: proc(s: ^State) -> bool {
	if s.bot == 0 {
		return s.n_topics == 0 && s.n_receipts == 0 && s.n_permissions == 0 && s.order == 0
	}
	if int(s.n_topics) > MAX_TOPICS || int(s.n_receipts) > MAX_RECEIPTS || s.n_topics == 0 || s.n_permissions > MAX_PERMISSIONS {return false}
	seen_unpinned := false
	for i in 0 ..< int(s.n_topics) {
		t := &s.topics[i]
		if !wb.topic_valid(t.id) {return false}
		if t.title_n == 0 || int(t.title_n) > MAX_TITLE || !wb.text_valid(string(t.title[:t.title_n])) {return false}
		for b in t.title[t.title_n:] {
			if b != 0 {return false}
		}
		for j in 0 ..< i {
			if s.topics[j].id == t.id || string(s.topics[j].title[:s.topics[j].title_n]) == string(t.title[:t.title_n]) {return false}
		}
		if t.pinned && seen_unpinned {return false}
		if !t.pinned {seen_unpinned = true}
		if t.life > .Archived {return false}
		if t.life == .Snoozed {
			if t.deadline == 0 || t.deadline > MAX_TICK || !t.timed || t.deadline <= t.last_tick {return false}
		} else if t.deadline != 0 {
			return false
		}
		if t.last_tick > MAX_TICK || (!t.timed && t.last_tick != 0) {return false}
		if t.revision < 1 || t.revision > MAX_REVISION {return false}
		if t.n_events < 1 || int(t.n_events) > MAX_HISTORY || t.next_seq < Sequence(t.n_events) + 1 {return false}
		if t.next_seq - 1 > Sequence(t.n_events) && int(t.n_events) != MAX_HISTORY {return false}
		first := t.next_seq - Sequence(t.n_events)
		prev_rev := Revision(0)
		for k in 0 ..< int(t.n_events) {
			e := t.events[k]
			if e.seq != first + Sequence(k) || e.kind > .Permission_Resolved || !permission_event_valid(s, t, e) || (e.kind == .Policy_Set && e.arg != 0) || e.revision < prev_rev || e.revision > t.revision {return false}
			prev_rev = e.revision
		}
		if !permission_room(s, t, 0) {return false}
		if !policy_valid(&t.policy) || !repository_valid(&t.repository) {return false}
		if t.events[t.n_events - 1].revision != t.revision {return false}
		for k in int(t.n_events) ..< MAX_HISTORY {
			if t.events[k] != {} {return false}
		}
	}
	for k in int(s.n_topics) ..< MAX_TOPICS {
		if s.topics[k].id.n != 0 {return false}
	}
	for k in 0 ..< int(s.n_receipts) {
		rc := &s.receipts[k]
		if rc.request == 0 || !wb.topic_valid(rc.topic) {return false}
		i := find(s, rc.topic)
		if i < 0 || rc.revision < 1 || rc.revision > s.topics[i].revision {return false}
		for j in 0 ..< k {
			if s.receipts[j].request == rc.request {return false}
		}
	}
	return permissions_valid(s)
}
