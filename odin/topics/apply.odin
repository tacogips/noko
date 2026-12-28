package topics

import wb "../workboard"

// Allocate an empty, unbound state. This is the only allocation in the pure
// package; every operation below runs in constant memory.
state_new :: proc(allocator := context.allocator) -> (s: ^State, ok: bool) {
	p, err := new(State, allocator)
	if err != .None {return nil, false}
	p.allocator = allocator
	return p, true
}

state_free :: proc(s: ^State) {
	if s == nil {return}
	a := s.allocator
	free(s, a)
}

@(private)
title_ok :: proc(title: string) -> bool {
	return len(title) <= MAX_TITLE && wb.text_valid(title)
}

@(private)
find :: proc(s: ^State, id: Topic_ID) -> int {
	for i in 0 ..< int(s.n_topics) {
		if s.topics[i].id == id {return i}
	}
	return -1
}

@(private)
title_taken :: proc(s: ^State, title: string, except: int) -> bool {
	for i in 0 ..< int(s.n_topics) {
		if i != except && string(s.topics[i].title[:s.topics[i].title_n]) == title {return true}
	}
	return false
}

@(private)
view_of :: proc(s: ^State, i: int) -> (v: View) {
	t := &s.topics[i]
	v.id, v.title_n, v.title, v.life, v.pinned = t.id, t.title_n, t.title, t.life, t.pinned
	v.revision = t.revision
	v.deadline = t.life == .Snoozed ? t.deadline : 0
	v.index = u8(i)
	v.policy = t.policy
	v.repository = t.repository
	return
}

@(private)
push_event :: proc(t: ^Topic, kind: Event_Kind, arg: u64) {
	if t.n_events == MAX_HISTORY {
		for i in 0 ..< MAX_HISTORY - 1 {t.events[i] = t.events[i + 1]}
		t.n_events -= 1
	}
	t.events[t.n_events] = Event{seq = t.next_seq, kind = kind, revision = t.revision, arg = arg}
	t.n_events += 1
	t.next_seq += 1
}

@(private)
pinned_count :: proc(s: ^State) -> int {
	n := 0
	for i in 0 ..< int(s.n_topics) {
		if s.topics[i].pinned {n += 1}
	}
	return n
}

// Remove the topic at `from` and reinsert it so it ends at index `to`.
@(private)
move :: proc(s: ^State, from, to: int) {
	t := s.topics[from]
	if from < to {
		for i in from ..< to {s.topics[i] = s.topics[i + 1]}
	} else {
		for i := from; i > to; i -= 1 {s.topics[i] = s.topics[i - 1]}
	}
	s.topics[to] = t
}

@(private)
scope :: proc(s: ^State, bot: MainBot_ID, target: Topic_ID, key: Key) -> (i: int, why: Reason) {
	if s.bot == 0 {return -1, .Missing}
	if bot != s.bot || key.bot != s.bot {return -1, .Wrong_Bot}
	if !wb.topic_valid(target) || !wb.topic_valid(key.topic) {return -1, .Invalid_Topic}
	if key.topic != target {return -1, .Scope_Mismatch}
	i = find(s, target)
	if i < 0 {return -1, .Missing}
	return i, .None
}

@(private)
movable :: proc(l: Lifecycle) -> bool {
	return l == .Active || l == .Paused || l == .Snoozed
}

@(private)
check_order_edit :: proc(life: Lifecycle, requested, current: Order_Version) -> Reason {
	if !movable(life) {return .Illegal_Transition}
	if requested != current {return .Stale_Order}
	if current == max(Order_Version) {return .Overflow}
	return .None
}

// Apply one command atomically: every denial happens before any mutation.
apply :: proc(s: ^State, cmd: Command) -> (r: Result) {
	r.order = s.order
	if c, is_create := cmd.op.(Create); is_create {
		r.reason = apply_create(s, cmd, c)
		if r.reason == .None {r.view = view_of(s, int(s.n_topics) - 1)}
		r.order = s.order
		return
	}
	i, why := scope(s, cmd.bot, cmd.target, cmd.key)
	if why != .None {r.reason = why;return}
	t := &s.topics[i]
	r.view = view_of(s, i)
	when MUTANT != "stale_bypass" {
		if t.revision != cmd.key.revision {r.reason = .Stale;return}
	}
	if t.revision >= MAX_REVISION || !permission_room(s, t, 1) {r.reason = .Overflow;return}
	kind: Event_Kind
	arg: u64
	order_edit := false
	switch o in cmd.op {
	case nil: r.reason = .Invalid;return
	case Create: r.reason = .Invalid;return
	case Rename:
		if !movable(t.life) {r.reason = .Illegal_Transition;return}
		if !title_ok(o.title) {r.reason = .Invalid_Title;return}
		if o.title == string(t.title[:t.title_n]) {r.reason = .No_Op;return}
		if title_taken(s, o.title, i) {r.reason = .Duplicate;return}
		t.title = {} // inline tail stays zero: the stored form is canonical
		t.title_n = u16(copy(t.title[:], o.title))
		kind = .Renamed
	case Reorder:
		r.reason = check_order_edit(t.life, cmd.order, s.order)
		if r.reason != .None {return}
		pins := pinned_count(s)
		lo, size := pins, int(s.n_topics) - pins
		if t.pinned {lo, size = 0, pins}
		idx := int(o.index)
		if idx >= size {r.reason = .Invalid;return}
		when MUTANT == "reverse_order" {idx = size - 1 - idx}
		if lo + idx == i {r.reason = .No_Op;return}
		move(s, i, lo + idx)
		i = lo + idx
		t = &s.topics[i]
		kind, arg, order_edit = .Reordered, u64(idx), true
	case Pin:
		r.reason = check_order_edit(t.life, cmd.order, s.order)
		if r.reason != .None {return}
		if t.pinned {r.reason = .No_Op;return}
		pins := pinned_count(s)
		move(s, i, pins)
		i = pins
		t = &s.topics[i]
		t.pinned = true
		kind, order_edit = .Pinned, true
	case Unpin:
		r.reason = check_order_edit(t.life, cmd.order, s.order)
		if r.reason != .None {return}
		if !t.pinned {r.reason = .No_Op;return}
		move(s, i, int(s.n_topics) - 1)
		i = int(s.n_topics) - 1
		t = &s.topics[i]
		t.pinned = false
		kind, order_edit = .Unpinned, true
	case Pause:
		if t.life != .Active {r.reason = .Illegal_Transition;return}
		t.life = .Paused
		kind = .Paused
	case Snooze:
		if t.life != .Active {r.reason = .Illegal_Transition;return}
		if o.now > MAX_TICK || o.until > MAX_TICK || o.until <= o.now || o.until - o.now > MAX_SNOOZE {
			r.reason = .Bad_Deadline
			return
		}
		if t.timed && o.now < t.last_tick {r.reason = .Clock_Regressed;return}
		t.life, t.deadline, t.last_tick, t.timed = .Snoozed, o.until, o.now, true
		kind, arg = .Snoozed, u64(o.until)
	case Resume:
		if o.now > MAX_TICK && (t.life == .Paused || t.life == .Snoozed) {r.reason = .Bad_Deadline;return}
		switch t.life {
		case .Paused: t.life = .Active
		case .Snoozed:
			if t.timed && o.now < t.last_tick {r.reason = .Clock_Regressed;return}
			if o.now < t.deadline {r.reason = .Not_Due;return}
			t.life, t.deadline, t.last_tick, t.timed = .Active, 0, o.now, true
		case .Active, .Settled, .Archived: r.reason = .Illegal_Transition;return
		}
		kind, arg = .Resumed, u64(o.now)
	case Settle:
		if !movable(t.life) {r.reason = .Illegal_Transition;return}
		t.life, t.deadline = .Settled, 0
		kind = .Settled
	case Archive:
		if t.life == .Archived {r.reason = .Illegal_Transition;return}
		t.life, t.deadline = .Archived, 0
		kind = .Archived
	case Set_Policy:
		if !movable(t.life) {r.reason = .Illegal_Transition;return}
		next := o.policy
		if !policy_valid(&next) {r.reason = .Invalid;return}
		repository, refused := sync_replace(t.repository, o.sync)
		if refused != .None {r.reason = refused;return}
		if next == t.policy && repository == t.repository {r.reason = .No_Op;return}
		t.policy, t.repository = next, repository
		kind = .Policy_Set
	}
	t.revision += 1
	push_event(t, kind, arg)
	when MUTANT == "history_leak" {
		if i > 0 {push_event(&s.topics[i - 1], kind, arg)}
	}
	if order_edit {s.order += 1}
	r.view = view_of(s, i)
	r.order = s.order
	return
}

@(private)
apply_create :: proc(s: ^State, cmd: Command, c: Create) -> Reason {
	if cmd.bot == 0 {return .Invalid}
	if s.bot != 0 && s.bot != cmd.bot {return .Wrong_Bot}
	if !wb.topic_valid(cmd.target) || !wb.topic_valid(cmd.key.topic) {return .Invalid_Topic}
	if cmd.key.bot != cmd.bot || cmd.key.topic != cmd.target {return .Scope_Mismatch}
	if cmd.key.revision != 0 {return .Stale}
	if cmd.order != s.order {return .Stale_Order}
	if !title_ok(c.title) {return .Invalid_Title}
	policy := c.policy
	if !policy_valid(&policy) {return .Invalid}
	repository, refused := repository_create(c.repository)
	if refused != .None {return refused}
	if find(s, cmd.target) >= 0 {return .Duplicate}
	if title_taken(s, c.title, -1) {return .Duplicate}
	if s.n_topics >= MAX_TOPICS {return .Limit}
	if s.order == max(Order_Version) {return .Overflow}
	s.bot = cmd.bot
	t := &s.topics[s.n_topics]
	t^ = {}
	t.id = cmd.target
	t.title_n = u16(copy(t.title[:], c.title))
	t.revision, t.next_seq = 1, 1
	t.policy = policy
	t.repository = repository
	s.n_topics += 1
	push_event(t, .Created, 0)
	s.order += 1
	return .None
}

// Durable launch admission decision. Records one receipt and one event on a
// fresh request; never edits policy, never executes anything.
admit :: proc(s: ^State, bot: MainBot_ID, target: Topic_ID, key: Key, request: Request_ID) -> (r: Admit_Result) {
	if request == 0 {r.reason = .Invalid;return}
	i, why := scope(s, bot, target, key)
	if why != .None {r.reason = why;return}
	t := &s.topics[i]
	r.life, r.revision = t.life, t.revision
	when MUTANT != "stale_bypass" {
		if t.revision != key.revision {r.reason = .Stale;return}
	}
	if t.life != .Active {r.reason = .Not_Active;return}
	for k in 0 ..< int(s.n_receipts) {
		rc := &s.receipts[k]
		if rc.request != request {continue}
		if rc.topic == target && rc.revision == key.revision {return Admit_Result{life = t.life, revision = t.revision}}
		r.reason = .Conflict
		return
	}
	if s.n_receipts >= MAX_RECEIPTS {r.reason = .Admission_Full;return}
	if t.revision >= MAX_REVISION || !permission_room(s, t, 1) {r.reason = .Overflow;return}
	s.receipts[s.n_receipts] = Receipt{request, target, key.revision}
	s.n_receipts += 1
	push_event(t, .Admitted, u64(request))
	r.fresh = true
	return
}

// Exact-binding lookup. Current means the topic still has the revision the
// receipt was granted at; any later policy edit revokes it permanently.
receipt_lookup :: proc(s: ^State, bot: MainBot_ID, target: Topic_ID, key: Key, request: Request_ID) -> (st: Receipt_State, why: Reason) {
	if request == 0 {return .Absent, .Invalid}
	i, w := scope(s, bot, target, key)
	if w != .None {return .Absent, w}
	for k in 0 ..< int(s.n_receipts) {
		rc := &s.receipts[k]
		if rc.request != request {continue}
		if rc.topic != target || rc.revision != key.revision {return .Conflict, .None}
		return s.topics[i].revision == rc.revision ? .Current : .Revoked, .None
	}
	return .Absent, .None
}

get :: proc(s: ^State, bot: MainBot_ID, id: Topic_ID) -> (v: View, why: Reason) {
	if s.bot == 0 {return {}, .Missing}
	if bot != s.bot {return {}, .Wrong_Bot}
	if !wb.topic_valid(id) {return {}, .Invalid_Topic}
	i := find(s, id)
	if i < 0 {return {}, .Missing}
	return view_of(s, i), .None
}

// Copy the list in display order into out; returns the count. Includes
// archives. An unbound instance lists nothing and registers nothing.
list :: proc(s: ^State, bot: MainBot_ID, out: ^[MAX_TOPICS]View) -> (n: int, why: Reason) {
	if s.bot == 0 {return 0, .None}
	if bot != s.bot {return 0, .Wrong_Bot}
	for i in 0 ..< int(s.n_topics) {out[i] = view_of(s, i)}
	return int(s.n_topics), .None
}

Cursor :: struct {
	bot:   MainBot_ID,
	topic: Topic_ID,
	after: Sequence,
}

// Isolated cursor read of one topic's retained events, limit 1..32.
history :: proc(s: ^State, target: Topic_ID, cur: Cursor, limit: int) -> (p: Page) {
	if limit < 1 || limit > MAX_HISTORY {p.reason = .Invalid;return}
	i, why := scope(s, cur.bot, target, Key{cur.bot, cur.topic, 0})
	if why != .None {p.reason = why;return}
	t := &s.topics[i]
	p.latest = t.next_seq - 1
	p.oldest = t.events[0].seq
	p.cursor = cur.after
	if cur.after > p.latest {p.reason = .Cursor_Future;return}
	if cur.after + 1 < p.oldest {p.reason = .Cursor_Expired;return}
	for k in 0 ..< int(t.n_events) {
		e := t.events[k]
		if e.seq <= cur.after {continue}
		if int(p.n) == limit {break}
		p.events[p.n] = e
		if e.kind == .Permission_Requested || e.kind == .Permission_Resolved {
			permission := &s.permissions[e.arg - 1]
			p.events[p.n].arg = 0 // the registration index covers the whole store
			pin := &permission.pin.scope
			p.permissions[p.n] = {
				task_n = pin.task_n, task = pin.task, generation = pin.generation,
				run_id = pin.run_id, park = pin.park, question = pin.question, digest = pin.digest,
				policy_revision = pin.key.revision,
			}
			if e.kind == .Permission_Resolved {p.permissions[p.n].answer = permission.answer}
		}
		p.n += 1
		p.cursor = e.seq
	}
	return
}
