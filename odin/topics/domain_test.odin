#+test
package topics

import wb "../workboard"
import "core:testing"

BOT :: MainBot_ID(7)

T :: proc(s: string) -> Topic_ID {
	t, _ := wb.topic_make(s)
	return t
}

fresh :: proc(t: ^testing.T) -> ^State {
	s, ok := state_new(context.allocator)
	testing.expect(t, ok)
	return s
}

// Digest of every logical field, to prove denials change nothing.
digest :: proc(s: ^State) -> u64 {
	h: u64 = 0xcbf29ce484222325
	mix :: proc(h: ^u64, v: u64) {
		x := v
		for _ in 0 ..< 8 {
			h^ = (h^ ~ (x & 0xff)) * 0x100000001b3
			x >>= 8
		}
	}
	mix(&h, u64(s.bot));mix(&h, u64(s.order));mix(&h, u64(s.n_topics));mix(&h, u64(s.n_receipts))
	for i in 0 ..< int(s.n_topics) {
		tt := &s.topics[i]
		for b in tt.id.bytes {mix(&h, u64(b))}
		mix(&h, u64(tt.id.n));mix(&h, u64(tt.title_n))
		for b in tt.title[:tt.title_n] {mix(&h, u64(b))}
		mix(&h, u64(tt.life));mix(&h, tt.pinned ? 1 : 0);mix(&h, u64(tt.revision))
		mix(&h, u64(tt.deadline));mix(&h, u64(tt.last_tick));mix(&h, u64(tt.next_seq));mix(&h, u64(tt.n_events))
		for k in 0 ..< int(tt.n_events) {
			e := tt.events[k]
			mix(&h, u64(e.seq));mix(&h, u64(e.kind));mix(&h, u64(e.revision));mix(&h, e.arg)
		}
		// Policy holds only bytes and bools, so it has no padding.
		stored := tt.policy
		for b in (cast(^[size_of(Policy)]u8)&stored)^ {mix(&h, u64(b))}
		repository := tt.repository
		for b in (cast(^[size_of(Repository)]u8)&repository)^ {mix(&h, u64(b))}
	}
	for k in 0 ..< int(s.n_receipts) {
		mix(&h, u64(s.receipts[k].request));mix(&h, u64(s.receipts[k].revision))
	}
	return h
}

keyof :: proc(s: ^State, id: Topic_ID) -> Key {
	v, _ := get(s, BOT, id)
	return Key{BOT, id, v.revision}
}

mk :: proc(t: ^testing.T, s: ^State, id: string, title: string) -> Result {
	r := apply(s, Command{bot = BOT, target = T(id), key = Key{BOT, T(id), 0}, order = s.order, op = Create{title = title}})
	testing.expect_value(t, r.reason, Reason.None)
	return r
}

// Edit with the observed key and the current order version.
ed :: proc(s: ^State, id: string, op: Op) -> Result {
	return apply(s, Command{bot = BOT, target = T(id), key = keyof(s, T(id)), order = s.order, op = op})
}

// Run an edit and require that every denial leaves the state byte-for-byte equal.
denied :: proc(t: ^testing.T, s: ^State, id: string, op: Op, want: Reason, loc := #caller_location) {
	before := digest(s)
	r := ed(s, id, op)
	testing.expect_value(t, r.reason, want, loc)
	testing.expect_value(t, digest(s), before, loc)
}

order_of :: proc(s: ^State) -> (out: [MAX_TOPICS]Topic_ID, n: int) {
	list: [MAX_TOPICS]View
	n, _ = topics_list(s, &list)
	for i in 0 ..< n {out[i] = list[i].id}
	return
}

// Single-letter topic name to its canonical identifier.
named :: proc(c: u8) -> Topic_ID {
	id: Topic_ID
	copy(id.bytes[:], "topic:")
	id.bytes[6] = c
	id.n = 7
	return id
}

topics_list :: proc(s: ^State, out: ^[MAX_TOPICS]View) -> (int, Reason) {
	return list(s, BOT, out)
}

expect_order :: proc(t: ^testing.T, s: ^State, want: ..string, loc := #caller_location) {
	got, n := order_of(s)
	testing.expect_value(t, n, len(want), loc)
	for w, i in want {
		if i < n {testing.expect(t, got[i] == named(w[0]), "topic order mismatch", loc = loc)}
	}
}

@(test)
forged_noncanonical_ids_are_rejected_everywhere :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	good := T("topic:alpha")
	mk(t, s, "topic:alpha", "Alpha")
	forged: [5]Topic_ID
	forged[0] = good;forged[0].bytes[len("topic:alpha") + 3] = 'x' // unused inline data
	forged[1] = good;forged[1].n = 255 // length past the buffer
	forged[2] = good;forged[2].n = 3 // truncated prefix
	forged[3] = T("topic:upper");forged[3].bytes[6] = 'U'
	forged[4] = Topic_ID{}
	for f in forged {
		testing.expect(t, !wb.topic_valid(f))
		before := digest(s)
		_, why := get(s, BOT, f)
		testing.expect_value(t, why, Reason.Invalid_Topic)
		r := apply(s, Command{bot = BOT, target = f, key = Key{BOT, f, 0}, order = s.order, op = Create{title = "Forged"}})
		testing.expect_value(t, r.reason, Reason.Invalid_Topic)
		r = apply(s, Command{bot = BOT, target = f, key = Key{BOT, f, 1}, order = s.order, op = Pause{}})
		testing.expect_value(t, r.reason, Reason.Invalid_Topic)
		// A forged key beside a canonical target is also refused.
		r = apply(s, Command{bot = BOT, target = good, key = Key{BOT, f, 1}, order = s.order, op = Pause{}})
		testing.expect_value(t, r.reason, Reason.Invalid_Topic)
		a := admit(s, BOT, f, Key{BOT, f, 1}, 1)
		testing.expect_value(t, a.reason, Reason.Invalid_Topic)
		a = admit(s, BOT, good, Key{BOT, f, 1}, 1)
		testing.expect_value(t, a.reason, Reason.Invalid_Topic)
		p := history(s, f, Cursor{BOT, f, 0}, 1)
		testing.expect_value(t, p.reason, Reason.Invalid_Topic)
		p = history(s, good, Cursor{BOT, f, 0}, 1)
		testing.expect_value(t, p.reason, Reason.Invalid_Topic)
		testing.expect_value(t, digest(s), before)
	}
}

@(test)
first_create_binds_one_mainbot_and_reads_register_nothing :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	before := digest(s)
	_, why := get(s, BOT, T("topic:a"))
	testing.expect_value(t, why, Reason.Missing)
	out: [MAX_TOPICS]View
	n, lwhy := list(s, BOT, &out)
	testing.expect(t, n == 0 && lwhy == .None)
	testing.expect_value(t, admit(s, BOT, T("topic:a"), Key{BOT, T("topic:a"), 1}, 1).reason, Reason.Missing)
	testing.expect_value(t, history(s, T("topic:a"), Cursor{BOT, T("topic:a"), 0}, 1).reason, Reason.Missing)
	testing.expect_value(t, digest(s), before)
	r := apply(s, Command{bot = 0, target = T("topic:a"), key = Key{0, T("topic:a"), 0}, op = Create{title = "A"}})
	testing.expect_value(t, r.reason, Reason.Invalid)
	r = apply(s, Command{bot = BOT, target = T("topic:a"), key = Key{BOT, T("topic:a"), 1}, op = Pause{}})
	testing.expect_value(t, r.reason, Reason.Missing)
	mk(t, s, "topic:a", "A")
	mk(t, s, "topic:b", "B")
	testing.expect_value(t, s.bot, BOT)
	other := MainBot_ID(8)
	r = apply(s, Command{bot = other, target = T("topic:c"), key = Key{other, T("topic:c"), 0}, order = s.order, op = Create{title = "C"}})
	testing.expect_value(t, r.reason, Reason.Wrong_Bot)
	_, why = get(s, other, T("topic:a"))
	testing.expect_value(t, why, Reason.Wrong_Bot)
	testing.expect_value(t, r.order, s.order)
	denied(t, s, "topic:a", Create{title = "dup"}, .Stale) // create needs revision 0 in the key
	r = apply(s, Command{bot = BOT, target = T("topic:a"), key = Key{BOT, T("topic:a"), 0}, order = s.order, op = Create{title = "Other"}})
	testing.expect_value(t, r.reason, Reason.Duplicate)
	r = apply(s, Command{bot = BOT, target = T("topic:z"), key = Key{BOT, T("topic:z"), 0}, order = s.order, op = Create{title = "A"}})
	testing.expect_value(t, r.reason, Reason.Duplicate) // same title
	r = apply(s, Command{bot = BOT, target = T("topic:z"), key = Key{BOT, T("topic:z"), 0}, order = s.order + 1, op = Create{title = "Z"}})
	testing.expect_value(t, r.reason, Reason.Stale_Order)
	testing.expect(t, state_valid(s))
}

@(test)
topic_table_is_bounded :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	for i in 0 ..< MAX_TOPICS {
		id := [?]u8{'t', 'o', 'p', 'i', 'c', ':', u8('a' + i / 10), u8('a' + i % 10)}
		mk(t, s, string(id[:]), string(id[:]))
	}
	before := digest(s)
	r := apply(s, Command{bot = BOT, target = T("topic:zz"), key = Key{BOT, T("topic:zz"), 0}, order = s.order, op = Create{title = "zz"}})
	testing.expect_value(t, r.reason, Reason.Limit)
	testing.expect_value(t, digest(s), before)
	testing.expect(t, state_valid(s))
}

@(test)
rename_keeps_id_and_exact_japanese_bytes :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	mk(t, s, "topic:alpha", "Alpha")
	mk(t, s, "topic:beta", "Beta")
	title := "日本語のトピック 🗂"
	r := ed(s, "topic:alpha", Rename{title})
	testing.expect_value(t, r.reason, Reason.None)
	testing.expect_value(t, r.view.id, T("topic:alpha"))
	testing.expect_value(t, r.view.revision, Revision(2))
	testing.expect_value(t, view_title(&r.view), title)
	denied(t, s, "topic:alpha", Rename{title}, .No_Op)
	denied(t, s, "topic:alpha", Rename{"Beta"}, .Duplicate)
	denied(t, s, "topic:alpha", Rename{""}, .Invalid_Title)
	denied(t, s, "topic:alpha", Rename{"  \t"}, .Invalid_Title)
	denied(t, s, "topic:alpha", Rename{"a\x00b"}, .Invalid_Title)
	denied(t, s, "topic:alpha", Rename{"\xff\xfe"}, .Invalid_Title)
	long: [257]u8
	for &b in long {b = 'x'}
	denied(t, s, "topic:alpha", Rename{string(long[:])}, .Invalid_Title)
	r = ed(s, "topic:alpha", Rename{string(long[:256])})
	testing.expect_value(t, r.reason, Reason.None)
	testing.expect_value(t, int(r.view.title_n), 256)
	// A shorter replacement leaves no stale tail bytes: state stays canonical.
	r = ed(s, "topic:alpha", Rename{"short"})
	testing.expect_value(t, r.reason, Reason.None)
	testing.expect(t, state_valid(s))
	// Rename never changes the other topic or lifecycle.
	b, _ := get(s, BOT, T("topic:beta"))
	testing.expect_value(t, b.revision, Revision(1))
	testing.expect_value(t, r.view.life, Lifecycle.Active)
}

@(test)
reorder_pin_unpin_are_explicit_and_stable :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	for n in ([]string{"a", "b", "c", "d"}) {
		id := [?]u8{'t', 'o', 'p', 'i', 'c', ':', n[0]}
		mk(t, s, string(id[:]), n)
	}
	expect_order(t, s, "a", "b", "c", "d")
	testing.expect_value(t, s.order, Order_Version(4))
	r := ed(s, "topic:d", Reorder{0})
	testing.expect_value(t, r.reason, Reason.None)
	expect_order(t, s, "d", "a", "b", "c")
	testing.expect_value(t, r.order, Order_Version(5))
	r = ed(s, "topic:d", Reorder{3})
	expect_order(t, s, "a", "b", "c", "d")
	denied(t, s, "topic:d", Reorder{3}, .No_Op)
	denied(t, s, "topic:d", Reorder{4}, .Invalid)
	r = ed(s, "topic:c", Pin{})
	expect_order(t, s, "c", "a", "b", "d")
	r = ed(s, "topic:a", Pin{})
	expect_order(t, s, "c", "a", "b", "d")
	denied(t, s, "topic:a", Pin{}, .No_Op)
	denied(t, s, "topic:a", Reorder{2}, .Invalid) // pinned group has two members
	r = ed(s, "topic:a", Reorder{0})
	expect_order(t, s, "a", "c", "b", "d")
	r = ed(s, "topic:b", Reorder{1})
	testing.expect_value(t, r.reason, Reason.None)
	expect_order(t, s, "a", "c", "d", "b")
	r = ed(s, "topic:a", Unpin{})
	expect_order(t, s, "c", "d", "b", "a")
	denied(t, s, "topic:a", Unpin{}, .No_Op)
	// Stale order version fails closed, revision key alone is not enough.
	r = apply(s, Command{bot = BOT, target = T("topic:b"), key = keyof(s, T("topic:b")), order = s.order - 1, op = Reorder{0}})
	testing.expect_value(t, r.reason, Reason.Stale_Order)
	// Non-order edits preserve order version and everyone else's revision.
	ov := s.order
	r = ed(s, "topic:b", Pause{})
	testing.expect_value(t, s.order, ov)
	// Reorder must keep a permutation with each topic exactly once.
	_, n := order_of(s)
	testing.expect_value(t, n, 4)
	testing.expect(t, state_valid(s))
}

@(test)
lifecycle_edges_and_snooze_boundaries :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	mk(t, s, "topic:a", "A")
	denied(t, s, "topic:a", Resume{now = 5}, .Illegal_Transition)
	testing.expect_value(t, ed(s, "topic:a", Pause{}).reason, Reason.None)
	denied(t, s, "topic:a", Pause{}, .Illegal_Transition)
	denied(t, s, "topic:a", Snooze{now = 10, until = 20}, .Illegal_Transition)
	testing.expect_value(t, ed(s, "topic:a", Resume{now = 0}).reason, Reason.None) // paused: immediate
	// Snooze duration bounds: 0 and negative, 86401 rejected, 86400 allowed.
	denied(t, s, "topic:a", Snooze{now = 100, until = 100}, .Bad_Deadline)
	denied(t, s, "topic:a", Snooze{now = 100, until = 99}, .Bad_Deadline)
	denied(t, s, "topic:a", Snooze{now = 100, until = 100 + MAX_SNOOZE + 1}, .Bad_Deadline)
	denied(t, s, "topic:a", Snooze{now = MAX_TICK, until = MAX_TICK + 1}, .Bad_Deadline)
	denied(t, s, "topic:a", Snooze{now = MAX_TICK + 1, until = MAX_TICK + 2}, .Bad_Deadline)
	r := ed(s, "topic:a", Snooze{now = 100, until = 100 + MAX_SNOOZE})
	testing.expect_value(t, r.reason, Reason.None)
	testing.expect_value(t, r.view.life, Lifecycle.Snoozed)
	testing.expect_value(t, r.view.deadline, Tick(100 + MAX_SNOOZE))
	// Expiry alone never changes state: admission stays denied until resume.
	before := digest(s)
	a := admit(s, BOT, T("topic:a"), keyof(s, T("topic:a")), 9)
	testing.expect_value(t, a.reason, Reason.Not_Active)
	testing.expect_value(t, a.life, Lifecycle.Snoozed)
	testing.expect_value(t, digest(s), before)
	deadline := Tick(100 + MAX_SNOOZE)
	denied(t, s, "topic:a", Resume{now = deadline - 1}, .Not_Due)
	denied(t, s, "topic:a", Resume{now = 99}, .Clock_Regressed)
	denied(t, s, "topic:a", Resume{now = MAX_TICK + 1}, .Bad_Deadline)
	denied(t, s, "topic:a", Pause{}, .Illegal_Transition)
	r = ed(s, "topic:a", Resume{now = deadline})
	testing.expect_value(t, r.reason, Reason.None)
	testing.expect_value(t, r.view.life, Lifecycle.Active)
	testing.expect_value(t, r.view.deadline, Tick(0))
	// Equal and later samples work; an earlier sample than the last timed edit fails.
	denied(t, s, "topic:a", Snooze{now = deadline - 1, until = deadline + 5}, .Clock_Regressed)
	r = ed(s, "topic:a", Snooze{now = deadline, until = deadline + 1})
	testing.expect_value(t, r.reason, Reason.None)
	r = ed(s, "topic:a", Resume{now = deadline + 2})
	testing.expect_value(t, r.reason, Reason.None)
	// Settled allows only archive; archive freezes everything.
	testing.expect_value(t, ed(s, "topic:a", Settle{}).reason, Reason.None)
	denied(t, s, "topic:a", Pause{}, .Illegal_Transition)
	denied(t, s, "topic:a", Resume{now = 1}, .Illegal_Transition)
	denied(t, s, "topic:a", Rename{"X"}, .Illegal_Transition)
	denied(t, s, "topic:a", Pin{}, .Illegal_Transition)
	denied(t, s, "topic:a", Settle{}, .Illegal_Transition)
	testing.expect_value(t, admit(s, BOT, T("topic:a"), keyof(s, T("topic:a")), 10).reason, Reason.Not_Active)
	testing.expect_value(t, ed(s, "topic:a", Archive{}).reason, Reason.None)
	denied(t, s, "topic:a", Archive{}, .Illegal_Transition)
	denied(t, s, "topic:a", Rename{"X"}, .Illegal_Transition)
	denied(t, s, "topic:a", Reorder{0}, .Illegal_Transition)
	a = admit(s, BOT, T("topic:a"), keyof(s, T("topic:a")), 11)
	testing.expect_value(t, a.reason, Reason.Not_Active)
	testing.expect_value(t, a.life, Lifecycle.Archived)
	// Archive from paused and snoozed clears the deadline.
	mk(t, s, "topic:b", "B")
	ed(s, "topic:b", Snooze{now = 1, until = 2})
	r = ed(s, "topic:b", Archive{})
	testing.expect_value(t, r.view.deadline, Tick(0))
	testing.expect(t, state_valid(s))
}

@(test)
stale_revision_wins_and_changes_nothing :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	mk(t, s, "topic:a", "A")
	mk(t, s, "topic:b", "B")
	old := keyof(s, T("topic:a"))
	testing.expect_value(t, ed(s, "topic:a", Rename{"A2"}).reason, Reason.None)
	before := digest(s)
	r := apply(s, Command{bot = BOT, target = T("topic:a"), key = old, order = s.order, op = Pause{}})
	testing.expect_value(t, r.reason, Reason.Stale)
	testing.expect_value(t, admit(s, BOT, T("topic:a"), old, 1).reason, Reason.Stale)
	// A key for another topic never authorizes this one, even at equal revision.
	kb := keyof(s, T("topic:b"))
	r = apply(s, Command{bot = BOT, target = T("topic:a"), key = kb, order = s.order, op = Pause{}})
	testing.expect_value(t, r.reason, Reason.Scope_Mismatch)
	testing.expect_value(t, admit(s, BOT, T("topic:a"), kb, 1).reason, Reason.Scope_Mismatch)
	r = apply(s, Command{bot = BOT, target = T("topic:zz"), key = Key{BOT, T("topic:zz"), 1}, order = s.order, op = Pause{}})
	testing.expect_value(t, r.reason, Reason.Missing)
	testing.expect_value(t, digest(s), before)
}

@(test)
admission_is_conditional_idempotent_and_revocable :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	mk(t, s, "topic:a", "A")
	mk(t, s, "topic:b", "B")
	ka, kb := keyof(s, T("topic:a")), keyof(s, T("topic:b"))
	testing.expect_value(t, admit(s, BOT, T("topic:a"), ka, 0).reason, Reason.Invalid)
	a := admit(s, BOT, T("topic:a"), ka, 1)
	testing.expect(t, a.reason == .None && a.fresh)
	testing.expect_value(t, s.n_receipts, u16(1))
	// A retry of the same binding grants nothing new.
	a = admit(s, BOT, T("topic:a"), ka, 1)
	testing.expect(t, a.reason == .None && !a.fresh)
	testing.expect_value(t, s.n_receipts, u16(1))
	// The same id for another topic or another revision conflicts, without effect.
	before := digest(s)
	testing.expect_value(t, admit(s, BOT, T("topic:b"), kb, 1).reason, Reason.Conflict)
	testing.expect_value(t, digest(s), before)
	rs, _ := receipt_lookup(s, BOT, T("topic:a"), ka, 1)
	testing.expect_value(t, rs, Receipt_State.Current)
	rs, _ = receipt_lookup(s, BOT, T("topic:a"), ka, 2)
	testing.expect_value(t, rs, Receipt_State.Absent)
	rs, _ = receipt_lookup(s, BOT, T("topic:b"), kb, 1)
	testing.expect_value(t, rs, Receipt_State.Conflict)
	// Admission does not change policy: revision stays, a second request is fine.
	testing.expect_value(t, keyof(s, T("topic:a")), ka)
	a = admit(s, BOT, T("topic:a"), ka, 2)
	testing.expect(t, a.fresh)
	// Pausing revokes and stays revoked after resume at a new revision.
	testing.expect_value(t, ed(s, "topic:a", Pause{}).reason, Reason.None)
	rs, _ = receipt_lookup(s, BOT, T("topic:a"), ka, 1)
	testing.expect_value(t, rs, Receipt_State.Revoked)
	testing.expect_value(t, admit(s, BOT, T("topic:a"), ka, 3).reason, Reason.Stale)
	testing.expect_value(t, admit(s, BOT, T("topic:a"), keyof(s, T("topic:a")), 3).reason, Reason.Not_Active)
	ed(s, "topic:a", Resume{now = 0})
	rs, _ = receipt_lookup(s, BOT, T("topic:a"), ka, 1)
	testing.expect_value(t, rs, Receipt_State.Revoked)
	testing.expect_value(t, admit(s, BOT, T("topic:a"), ka, 1).reason, Reason.Stale)
	nk := keyof(s, T("topic:a"))
	testing.expect(t, admit(s, BOT, T("topic:a"), nk, 3).fresh)
	// Other topic's receipts are untouched.
	testing.expect(t, admit(s, BOT, T("topic:b"), kb, 4).fresh)
	rs, _ = receipt_lookup(s, BOT, T("topic:b"), kb, 4)
	testing.expect_value(t, rs, Receipt_State.Current)
	testing.expect_value(t, admit(s, MainBot_ID(9), T("topic:a"), Key{9, T("topic:a"), nk.revision}, 5).reason, Reason.Wrong_Bot)
	testing.expect(t, state_valid(s))
}

@(test)
receipt_table_never_evicts_and_caps_fresh_requests :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	mk(t, s, "topic:a", "A")
	k := keyof(s, T("topic:a"))
	for i in 1 ..= MAX_RECEIPTS {
		testing.expect(t, admit(s, BOT, T("topic:a"), k, Request_ID(i)).fresh)
	}
	before := digest(s)
	testing.expect_value(t, admit(s, BOT, T("topic:a"), k, 5000).reason, Reason.Admission_Full)
	// An already recorded request is still answered when the table is full.
	a := admit(s, BOT, T("topic:a"), k, 1)
	testing.expect(t, a.reason == .None && !a.fresh)
	testing.expect_value(t, digest(s), before)
	testing.expect(t, state_valid(s))
}

@(test)
history_is_isolated_ordered_and_bounded :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	mk(t, s, "topic:a", "A")
	mk(t, s, "topic:b", "B")
	ed(s, "topic:a", Rename{"A1"})
	ed(s, "topic:a", Pause{})
	pa := history(s, T("topic:a"), Cursor{BOT, T("topic:a"), 0}, 32)
	testing.expect_value(t, pa.reason, Reason.None)
	testing.expect_value(t, pa.n, u8(3))
	kinds := [3]Event_Kind{.Created, .Renamed, .Paused}
	for i in 0 ..< 3 {
		testing.expect_value(t, pa.events[i].kind, kinds[i])
		testing.expect_value(t, pa.events[i].seq, Sequence(i + 1))
		testing.expect_value(t, pa.events[i].revision, Revision(i + 1))
	}
	pb := history(s, T("topic:b"), Cursor{BOT, T("topic:b"), 0}, 32)
	testing.expect_value(t, pb.n, u8(1)) // no leak from topic a
	testing.expect_value(t, pb.events[0].kind, Event_Kind.Created)
	// Cursor paging with limit, empty page keeps the cursor.
	p := history(s, T("topic:a"), Cursor{BOT, T("topic:a"), 0}, 2)
	testing.expect_value(t, p.n, u8(2))
	testing.expect_value(t, p.cursor, Sequence(2))
	p = history(s, T("topic:a"), Cursor{BOT, T("topic:a"), p.cursor}, 2)
	testing.expect_value(t, p.n, u8(1))
	testing.expect_value(t, p.cursor, Sequence(3))
	p = history(s, T("topic:a"), Cursor{BOT, T("topic:a"), 3}, 2)
	testing.expect_value(t, p.n, u8(0))
	testing.expect_value(t, p.cursor, Sequence(3))
	testing.expect_value(t, history(s, T("topic:a"), Cursor{BOT, T("topic:a"), 4}, 2).reason, Reason.Cursor_Future)
	testing.expect_value(t, history(s, T("topic:a"), Cursor{BOT, T("topic:b"), 0}, 2).reason, Reason.Scope_Mismatch)
	testing.expect_value(t, history(s, T("topic:a"), Cursor{BOT, T("topic:a"), 0}, 0).reason, Reason.Invalid)
	testing.expect_value(t, history(s, T("topic:a"), Cursor{BOT, T("topic:a"), 0}, 33).reason, Reason.Invalid)
	testing.expect_value(t, history(s, T("topic:a"), Cursor{MainBot_ID(3), T("topic:a"), 0}, 1).reason, Reason.Wrong_Bot)
	// Rollover keeps the last 32 and reports expiry of older cursors.
	testing.expect_value(t, ed(s, "topic:a", Resume{now = 0}).reason, Reason.None) // seq 4
	k := keyof(s, T("topic:a"))
	for i in 1 ..= 40 {testing.expect(t, admit(s, BOT, T("topic:a"), k, Request_ID(i)).fresh)} // seq 5..44
	// An edit of topic b adds exactly one event to b and none to a.
	testing.expect_value(t, ed(s, "topic:b", Rename{"B2"}).reason, Reason.None)
	tb := history(s, T("topic:b"), Cursor{BOT, T("topic:b"), 0}, 32)
	testing.expect_value(t, tb.n, u8(2))
	testing.expect_value(t, tb.events[1].kind, Event_Kind.Renamed)
	p = history(s, T("topic:a"), Cursor{BOT, T("topic:a"), 0}, 32)
	testing.expect_value(t, p.reason, Reason.Cursor_Expired)
	testing.expect_value(t, p.oldest, Sequence(13))
	testing.expect_value(t, p.latest, Sequence(44))
	p = history(s, T("topic:a"), Cursor{BOT, T("topic:a"), p.oldest - 1}, 32)
	testing.expect_value(t, p.reason, Reason.None)
	testing.expect_value(t, p.n, u8(32))
	testing.expect_value(t, p.events[0].seq, Sequence(13))
	testing.expect_value(t, p.cursor, Sequence(44))
	testing.expect(t, state_valid(s))
}

@(test)
revision_cap_fails_closed :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	mk(t, s, "topic:a", "A")
	s.topics[0].revision = MAX_REVISION
	s.topics[0].events[0].revision = MAX_REVISION
	k := keyof(s, T("topic:a"))
	before := digest(s)
	r := apply(s, Command{bot = BOT, target = T("topic:a"), key = k, order = s.order, op = Pause{}})
	testing.expect_value(t, r.reason, Reason.Overflow)
	testing.expect_value(t, admit(s, BOT, T("topic:a"), k, 1).reason, Reason.Overflow)
	testing.expect_value(t, digest(s), before)
}

@(test)
state_valid_rejects_forged_state :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	mk(t, s, "topic:a", "A")
	mk(t, s, "topic:b", "B")
	ed(s, "topic:a", Snooze{now = 1, until = 5})
	testing.expect(t, state_valid(s))
	saved, allocated := state_new()
	if !testing.expect(t, allocated) {return}
	defer state_free(saved)
	saved^ = s^
	s.topics[0].id.bytes[40] = 'q'
	testing.expect(t, !state_valid(s))
	s^ = saved^
	s.topics[0].deadline = 0
	testing.expect(t, !state_valid(s))
	s^ = saved^
	s.topics[1].pinned = true // pinned after an unpinned topic
	testing.expect(t, !state_valid(s))
	s^ = saved^
	s.topics[0].events[0].seq = 9
	testing.expect(t, !state_valid(s))
	s^ = saved^
	s.receipts[0] = Receipt{1, T("topic:a"), 1}
	s.n_receipts = 1
	testing.expect(t, state_valid(s))
	s.receipts[0].revision = 99
	testing.expect(t, !state_valid(s))
	s^ = saved^
	testing.expect(t, state_valid(s))
}
