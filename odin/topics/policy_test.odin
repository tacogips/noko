#+test
package topics

import "core:testing"

// Settings with one tag, one workflow and the given node state.
settings :: proc(tag: string, restrict: bool, node: string) -> (p: Policy) {
	list_add(&p.tags, tag)
	p.restrict_nodes = restrict
	if node != "" {list_add(&p.nodes, node)}
	list_add(&p.workflows, "wf")
	return
}

@(test)
set_policy_replaces_all_settings_once_and_fences_old_revisions :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	mk(t, s, "topic:a", "A")
	mk(t, s, "topic:b", "B")
	peer := s.topics[1]
	first := settings("rust", true, "node-a")
	before := keyof(s, T("topic:a"))
	testing.expect_value(t, admit(s, BOT, T("topic:a"), before, 5).reason, Reason.None)
	order := s.order
	r := ed(s, "topic:a", Set_Policy{policy = first})
	testing.expect_value(t, r.reason, Reason.None)
	testing.expect_value(t, r.view.revision, before.revision + 1)
	testing.expect(t, r.view.policy == first)
	testing.expect_value(t, s.order, order)
	testing.expect_value(t, s.topics[0].events[s.topics[0].n_events - 1].kind, Event_Kind.Policy_Set)
	testing.expect(t, s.topics[1] == peer, "peer changed")
	denied(t, s, "topic:a", Set_Policy{policy = first}, .No_Op)
	// Restoring identical earlier settings never restores an earlier revision.
	testing.expect_value(t, ed(s, "topic:a", Set_Policy{}).reason, Reason.None)
	testing.expect(t, s.topics[0].policy == {}, "reset kept settings")
	testing.expect_value(t, admit(s, BOT, T("topic:a"), before, 6).reason, Reason.Stale)
	state, _ := receipt_lookup(s, BOT, T("topic:a"), before, 5)
	testing.expect_value(t, state, Receipt_State.Revoked)
	stale := apply(s, Command{bot = BOT, target = T("topic:a"), key = before, op = Set_Policy{policy = first}})
	testing.expect_value(t, stale.reason, Reason.Stale)
	testing.expect(t, state_valid(s))
}

@(test)
set_policy_follows_the_lifecycle_and_other_edits_keep_settings :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	mk(t, s, "topic:a", "A")
	want := settings("rust", true, "")
	testing.expect_value(t, ed(s, "topic:a", Pause{}).reason, Reason.None)
	testing.expect_value(t, ed(s, "topic:a", Set_Policy{policy = want}).reason, Reason.None)
	testing.expect_value(t, ed(s, "topic:a", Resume{now = 1}).reason, Reason.None)
	testing.expect_value(t, ed(s, "topic:a", Snooze{now = 10, until = 20}).reason, Reason.None)
	testing.expect_value(t, ed(s, "topic:a", Set_Policy{}).reason, Reason.None)
	testing.expect_value(t, s.topics[0].deadline, Tick(20))
	testing.expect_value(t, ed(s, "topic:a", Set_Policy{policy = want}).reason, Reason.None)
	testing.expect_value(t, ed(s, "topic:a", Rename{"A2"}).reason, Reason.None)
	testing.expect(t, s.topics[0].policy == want, "rename lost settings")
	testing.expect_value(t, ed(s, "topic:a", Settle{}).reason, Reason.None)
	denied(t, s, "topic:a", Set_Policy{}, .Illegal_Transition)
	testing.expect_value(t, ed(s, "topic:a", Archive{}).reason, Reason.None)
	denied(t, s, "topic:a", Set_Policy{}, .Illegal_Transition)
	testing.expect(t, s.topics[0].policy == want, "archive lost settings")
}

@(test)
settings_are_bounded_canonical_and_checked_before_mutation :: proc(t: ^testing.T) {
	l: Tag_List
	long: [MAX_ENTRY + 1]u8
	for &b in long {b = 'a'}
	testing.expect(t, list_add(&l, string(long[:MAX_ENTRY])))
	for bad in ([]string{"", "-a", ".a", "a b", "a\"", "é", string(long[:])}) {
		testing.expect(t, !list_add(&l, bad), bad)
	}
	testing.expect(t, list_add(&l, "A.b_c-d:e/f"))
	testing.expect(t, !list_add(&l, "A.b_c-d:e/f"), "duplicate accepted")
	testing.expect(t, list_add(&l, "a.b_c-d:e/f"), "case is significant")
	digits := "01234"
	for c in 0 ..< MAX_ENTRIES - 3 {
		testing.expect(t, list_add(&l, digits[c:c + 1]))
	}
	testing.expect_value(t, int(l.n), MAX_ENTRIES)
	testing.expect(t, !list_add(&l, "z"), "ninth entry accepted")

	s := fresh(t)
	defer state_free(s)
	mk(t, s, "topic:a", "A")
	forged: [4]Policy
	forged[0].tags.n = MAX_ENTRIES + 1
	forged[1].tags.items[0].bytes[0] = 'x' // dirty unused slot
	forged[2] = settings("rust", false, "node-a") // nodes without an allowlist
	forged[3] = settings("rust", true, "node-a")
	forged[3].nodes.items[0].n = 255
	for p in forged {
		denied(t, s, "topic:a", Set_Policy{policy = p}, .Invalid)
		r := apply(s, Command{bot = BOT, target = T("topic:b"), key = Key{BOT, T("topic:b"), 0}, order = s.order, op = Create{title = "B", policy = p}})
		testing.expect_value(t, r.reason, Reason.Invalid)
	}
	testing.expect_value(t, int(s.n_topics), 1)
}

@(test)
placement_keeps_local_work_and_refuses_every_remote_candidate :: proc(t: ^testing.T) {
	absent := settings("rust", false, "")
	empty := settings("rust", true, "")
	named := settings("rust", true, "node-a")
	for p in ([]^Policy{&absent, &empty, &named}) {
		testing.expect_value(t, placement(p, Candidate{local = true}), Placement.Eligible)
	}
	remote := Candidate{node = "node-a"}
	testing.expect_value(t, placement(&absent, remote), Placement.Unsupported_Remote)
	testing.expect_value(t, placement(&empty, remote), Placement.Node_Excluded)
	testing.expect_value(t, placement(&named, remote), Placement.Unsupported_Remote)
	testing.expect_value(t, placement(&named, Candidate{node = "node-b"}), Placement.Node_Excluded)
}

@(test)
set_policy_refuses_crossed_missing_and_stale_archived_keys :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	mk(t, s, "topic:a", "A")
	mk(t, s, "topic:b", "B")
	want := settings("rust", true, "node-a")
	before := digest(s)
	crossed := apply(s, Command{bot = BOT, target = T("topic:a"), key = keyof(s, T("topic:b")), op = Set_Policy{policy = want}})
	testing.expect_value(t, crossed.reason, Reason.Scope_Mismatch)
	other := MainBot_ID(u64(BOT) + 1)
	foreign_bot := apply(s, Command{bot = other, target = T("topic:a"), key = Key{other, T("topic:a"), 1}, op = Set_Policy{policy = want}})
	testing.expect_value(t, foreign_bot.reason, Reason.Wrong_Bot)
	testing.expect_value(t, digest(s), before)
	denied(t, s, "topic:ghost", Set_Policy{policy = want}, .Missing)
	old := keyof(s, T("topic:a"))
	testing.expect_value(t, ed(s, "topic:a", Archive{}).reason, Reason.None)
	before = digest(s)
	stale := apply(s, Command{bot = BOT, target = T("topic:a"), key = old, op = Set_Policy{policy = want}})
	testing.expect_value(t, stale.reason, Reason.Stale)
	testing.expect_value(t, digest(s), before)
}

@(test)
repository_mode_is_retained_replaced_and_refused_without_partial_edits :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	root, ok := root_make("/synthetic/repo")
	testing.expect(t, ok)
	id := T("topic:repo")
	create := Create{title = "repo", repository = {kind = .Git_Repo, root = root}}
	r := apply(s, Command{bot = BOT, target = id, key = Key{BOT, id, 0}, order = s.order, op = create})
	testing.expect_value(t, r.reason, Reason.None)
	testing.expect_value(t, r.view.repository.mode, Sync_Mode.Git_Bundle_Delta)
	testing.expect_value(t, ed(s, "topic:repo", Set_Policy{sync = .Presynced}).reason, Reason.None)
	want := settings("rust", true, "node-a")
	kept := ed(s, "topic:repo", Set_Policy{policy = want})
	testing.expect_value(t, kept.reason, Reason.None)
	testing.expect_value(t, kept.view.repository.mode, Sync_Mode.Pre_Synced_Checkout)
	testing.expect(t, kept.view.repository.root == root && kept.view.repository.kind == .Git_Repo)
	denied(t, s, "topic:repo", Set_Policy{policy = want}, .No_Op)
	denied(t, s, "topic:repo", Set_Policy{policy = want, sync = .Remote_Ref}, .Remote_Ref_Unsupported)
	back := ed(s, "topic:repo", Set_Policy{policy = want, sync = .Bundle})
	testing.expect_value(t, back.view.repository.mode, Sync_Mode.Git_Bundle_Delta)
	mk(t, s, "topic:plain", "plain")
	denied(t, s, "topic:plain", Set_Policy{policy = want, sync = .Bundle}, .Not_Repository)
	for q in ([]Repository_Request{{kind = .Project, sync = .Bundle}, {kind = .Git_Repo, root = root, sync = .Remote_Ref}, {kind = .Git_Repo}, {kind = .General, root = root}}) {
		other := apply(s, Command{bot = BOT, target = T("topic:x"), key = Key{BOT, T("topic:x"), 0}, order = s.order, op = Create{title = "x", repository = q}})
		testing.expect(t, other.reason == .Not_Repository || other.reason == .Remote_Ref_Unsupported || other.reason == .Invalid)
	}
	testing.expect_value(t, int(s.n_topics), 2)
	testing.expect(t, state_valid(s))
}

@(test)
presynced_placement_needs_the_exact_checkout_before_the_remote_refusal :: proc(t: ^testing.T) {
	p: Policy
	root, _ := root_make("/synthetic/repo")
	warm := Repository{kind = .Git_Repo, mode = .Pre_Synced_Checkout, root = root}
	bundle := Repository{kind = .Git_Repo, mode = .Git_Bundle_Delta, root = root}
	id := T("topic:repo")
	for wrong in ([][]string{{}, {"checkout:other"}, {"checkout:repo2"}, {"repo"}}) {
		testing.expect_value(t, topic_placement(id, &warm, &p, Candidate{node = "n", capabilities = wrong}), Placement.Checkout_Missing)
		testing.expect_value(t, topic_placement(id, &bundle, &p, Candidate{node = "n", capabilities = wrong}), Placement.Unsupported_Remote)
	}
	exact := []string{"checkout:repo"}
	testing.expect_value(t, topic_placement(id, &warm, &p, Candidate{node = "n", capabilities = exact}), Placement.Unsupported_Remote)
	testing.expect_value(t, topic_placement(id, &warm, &p, Candidate{local = true}), Placement.Eligible)
	p.restrict_nodes = true
	testing.expect_value(t, topic_placement(id, &warm, &p, Candidate{node = "n", capabilities = exact}), Placement.Node_Excluded)
}

@(test)
set_policy_stops_at_the_revision_cap :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	mk(t, s, "topic:a", "A")
	s.topics[0].revision = MAX_REVISION
	s.topics[0].events[0].revision = MAX_REVISION
	denied(t, s, "topic:a", Set_Policy{policy = settings("rust", true, "")}, .Overflow)
}

@(test)
set_policy_history_rolls_over_without_touching_peers :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	mk(t, s, "topic:a", "A")
	mk(t, s, "topic:b", "B")
	peer := s.topics[1]
	choices := [2]Policy{settings("rust", true, ""), settings("go", false, "")}
	for i in 0 ..< MAX_HISTORY + 2 {
		testing.expect_value(t, ed(s, "topic:a", Set_Policy{policy = choices[i % 2]}).reason, Reason.None)
	}
	testing.expect_value(t, s.topics[0].revision, Revision(MAX_HISTORY + 3))
	testing.expect_value(t, int(s.topics[0].n_events), MAX_HISTORY)
	for e in s.topics[0].events {
		testing.expect(t, e.kind == .Policy_Set && e.arg == 0)
	}
	testing.expect(t, s.topics[1] == peer, "peer changed")
	testing.expect(t, state_valid(s))
}
