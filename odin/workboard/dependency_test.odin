#+test
package workboard

import "core:crypto/ed25519"
import "core:mem"
import "core:testing"
import ta "../taskattempt"

// Regression cases of the R5 hierarchy and prerequisite contract. They run the
// production commands and reads only.

DEMO :: "topic:tree"

@(private = "file")
spawn :: proc(t: ^testing.T, s: ^State, kind: Kind, title: string, parent: Task_ID = 0) -> Task_ID {
	r := step(t, s, Create{topic = T(DEMO), kind = kind, title = title, parent = parent})
	testing.expect_value(t, r.reason, Reason.None)
	return r.task
}

@(private = "file")
rev_of :: proc(s: ^State, id: Task_ID) -> u64 {
	return s.tasks[find_task(s, id)].revision
}

@(private = "file")
move_to :: proc(t: ^testing.T, s: ^State, id: Task_ID, to: Status) -> Reason {
	return step(t, s, Set_Status{id, to, rev_of(s, id)}).reason
}

@(private = "file")
finish_task :: proc(t: ^testing.T, s: ^State, id: Task_ID) {
	testing.expect_value(t, move_to(t, s, id, .In_Progress), Reason.None)
	testing.expect_value(t, move_to(t, s, id, .Done), Reason.None)
}

@(private = "file")
depend :: proc(t: ^testing.T, s: ^State, a, b: Task_ID) -> Reason {
	return step(t, s, Add_Dependency{T(DEMO), a, b}).reason
}

@(private = "file")
blockers_of :: proc(t: ^testing.T, s: ^State, id: Task_ID) -> []Task_ID {
	d, why := dependencies(s, id, context.temp_allocator)
	testing.expect_value(t, why, Reason.None)
	return d.blockers
}

@(private = "file")
same_ids :: proc(got: []Task_ID, want: []Task_ID) -> bool {
	if len(got) != len(want) {return false}
	for id, i in got {
		if id != want[i] {return false}
	}
	return true
}

@(test)
tree_diamond_depth_edges_and_shorter_path :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	p := spawn(t, &s, .Project, "root")
	a := spawn(t, &s, .Task, "a", p)
	b := spawn(t, &s, .Task, "b", p)
	d := spawn(t, &s, .Task, "d", a)
	g := spawn(t, &s, .Task, "g", d)
	testing.expect_value(t, step(t, &s, Locate{d, b}).reason, Reason.None)
	// The shorter path puts g one level below the root as well.
	testing.expect_value(t, step(t, &s, Locate{g, p}).reason, Reason.None)
	// A secondary parent cannot close a cycle.
	testing.expect_value(t, step(t, &s, Locate{a, g}).reason, Reason.Cycle)

	zero, zwhy := tree(&s, p, 0, context.temp_allocator)
	testing.expect_value(t, zwhy, Reason.None)
	testing.expect(t, len(zero.nodes) == 1 && len(zero.edges) == 0 && zero.truncated)

	one, owhy := tree(&s, p, 1, context.temp_allocator)
	testing.expect_value(t, owhy, Reason.None)
	testing.expect(t, len(one.nodes) == 4 && len(one.edges) == 3 && one.truncated)

	full, fwhy := tree(&s, p, 9, context.temp_allocator)
	testing.expect_value(t, fwhy, Reason.None)
	testing.expect(t, !full.truncated && len(full.nodes) == 5)
	// Every placement edge is listed, also towards an already seen child.
	testing.expect_value(t, len(full.edges), 6)
	dist: [8]int
	for n in full.nodes {dist[n.id] = n.depth}
	testing.expect(t, dist[p] == 0 && dist[a] == 1 && dist[b] == 1 && dist[g] == 1 && dist[d] == 2)
	seen_d, secondary := 0, 0
	for e in full.edges {
		if e.child == d {seen_d += 1}
		if !e.primary {secondary += 1}
	}
	testing.expect_value(t, seen_d, 2)
	testing.expect_value(t, secondary, 2)

	// One level short of the deepest edge still reports the cut.
	short, _ := tree(&s, p, 2, context.temp_allocator)
	testing.expect(t, short.truncated && len(short.nodes) == 5 && len(short.edges) == 5)
	// A cut exactly past the last level is not truncated.
	exact, _ := tree(&s, p, 3, context.temp_allocator)
	testing.expect(t, !exact.truncated && len(exact.edges) == 6)
	_, bad := tree(&s, p, MAX_ROWS, context.temp_allocator)
	testing.expect_value(t, bad, Reason.Invalid)
	_, missing := tree(&s, 99, 1, context.temp_allocator)
	testing.expect_value(t, missing, Reason.Missing_Task)
}

@(test)
twenty_parents_then_the_limit :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	first := spawn(t, &s, .Folder, "first")
	child := spawn(t, &s, .Task, "child", first)
	for _ in 1 ..< MAX_LOCATIONS {
		extra := spawn(t, &s, .Folder, "parent")
		testing.expect_value(t, step(t, &s, Locate{child, extra}).reason, Reason.None)
	}
	last := spawn(t, &s, .Folder, "late")
	testing.expect_value(t, step(t, &s, Locate{child, last}).reason, Reason.Location_Cap)
	// Repeating an existing placement at capacity stays a no-op.
	r := step(t, &s, Locate{child, first})
	testing.expect(t, r.reason == .None && !r.changed)
	tr, why := tree(&s, first, 3, context.temp_allocator)
	testing.expect_value(t, why, Reason.None)
	testing.expect_value(t, len(tr.nodes), 2)
}

@(test)
dependencies_are_independent_of_links_and_removal_is_exact :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	a := spawn(t, &s, .Task, "a")
	b := spawn(t, &s, .Task, "b")
	c := spawn(t, &s, .Task, "c")
	// A generic link is no prerequisite.
	testing.expect_value(t, step(t, &s, Add_Link{T(DEMO), a, b}).reason, Reason.None)
	testing.expect(t, same_ids(blockers_of(t, &s, a), nil))
	testing.expect_value(t, move_to(t, &s, a, .Todo), Reason.None)
	// The same pair as a prerequisite blocks and survives unlink.
	testing.expect_value(t, depend(t, &s, a, b), Reason.None)
	testing.expect(t, same_ids(blockers_of(t, &s, a), []Task_ID{b}))
	ul := step(t, &s, Remove_Link{T(DEMO), a, b})
	testing.expect(t, ul.reason == .None && ul.changed && ul.link == 1)
	testing.expect(t, same_ids(blockers_of(t, &s, a), []Task_ID{b}))
	testing.expect_value(t, step(t, &s, Remove_Link{T(DEMO), a, b}).reason, Reason.Not_Linked)
	// The converse removal keeps the link.
	testing.expect_value(t, step(t, &s, Add_Link{T(DEMO), a, b}).reason, Reason.None)
	testing.expect_value(t, step(t, &s, Remove_Dependency{T(DEMO), a, b}).reason, Reason.None)
	testing.expect(t, len(s.links) == 1 && same_ids(blockers_of(t, &s, a), nil))
	// IDs of removed links are never reused.
	testing.expect_value(t, step(t, &s, Add_Link{T(DEMO), b, c}).link, Link_ID(3))
	// Absent, reverse, duplicate, self and cyclic edges.
	testing.expect_value(t, step(t, &s, Remove_Dependency{T(DEMO), a, b}).reason, Reason.Not_Dependent)
	testing.expect_value(t, depend(t, &s, a, b), Reason.None)
	testing.expect_value(t, step(t, &s, Remove_Dependency{T(DEMO), b, a}).reason, Reason.Not_Dependent)
	testing.expect_value(t, depend(t, &s, a, b), Reason.Duplicate_Dependency)
	testing.expect_value(t, depend(t, &s, a, a), Reason.Self_Dependency)
	testing.expect_value(t, depend(t, &s, b, a), Reason.Dependency_Cycle)
	testing.expect_value(t, depend(t, &s, b, c), Reason.None)
	testing.expect_value(t, depend(t, &s, c, a), Reason.Dependency_Cycle)
	// Removing one of two entries keeps the other.
	testing.expect_value(t, depend(t, &s, a, c), Reason.None)
	testing.expect_value(t, step(t, &s, Remove_Dependency{T(DEMO), a, c}).reason, Reason.None)
	d, _ := dependencies(&s, a, context.temp_allocator)
	testing.expect(t, same_ids(d.direct, []Task_ID{b}) && same_ids(d.blockers, []Task_ID{b, c}))
	// A folder is not a task, and another topic is out of scope.
	f := spawn(t, &s, .Folder, "folder")
	testing.expect_value(t, depend(t, &s, a, f), Reason.Invalid_Kind)
	other := step(t, &s, Create{topic = T("topic:other"), kind = .Task, title = "x"})
	testing.expect_value(t, depend(t, &s, a, other.task), Reason.Scope_Mismatch)
	testing.expect_value(t, depend(t, &s, a, 77), Reason.Missing_Task)
}

@(test)
done_bridge_and_both_paths_block_until_the_last_is_removed :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	a := spawn(t, &s, .Task, "a")
	b := spawn(t, &s, .Task, "b")
	c := spawn(t, &s, .Task, "c")
	d := spawn(t, &s, .Task, "d")
	finish_task(t, &s, b)
	finish_task(t, &s, d)
	testing.expect_value(t, depend(t, &s, a, b), Reason.None)
	testing.expect_value(t, depend(t, &s, a, d), Reason.None)
	testing.expect_value(t, depend(t, &s, b, c), Reason.None)
	testing.expect_value(t, depend(t, &s, d, c), Reason.None)
	// Done intermediates are traversed, they never block themselves.
	testing.expect(t, same_ids(blockers_of(t, &s, a), []Task_ID{c}))
	testing.expect_value(t, move_to(t, &s, a, .Blocked), Reason.None)
	ur := rev_of(&s, a)
	before := state_digest(&s)
	testing.expect_value(t, step(t, &s, Unblock{a, ur}).reason, Reason.Unsatisfied_Dependency)
	testing.expect_value(t, state_digest(&s), before)
	// A stale revision and a wrong status keep their own reasons.
	testing.expect_value(t, step(t, &s, Unblock{a, ur + 1}).reason, Reason.Stale_Revision)
	testing.expect_value(t, step(t, &s, Unblock{c, rev_of(&s, c)}).reason, Reason.Illegal_Transition)
	// Removing one path leaves the other, the last removal frees it.
	testing.expect_value(t, step(t, &s, Remove_Dependency{T(DEMO), b, c}).reason, Reason.None)
	testing.expect(t, same_ids(blockers_of(t, &s, a), []Task_ID{c}))
	testing.expect_value(t, step(t, &s, Unblock{a, ur}).reason, Reason.Unsatisfied_Dependency)
	testing.expect_value(t, step(t, &s, Remove_Dependency{T(DEMO), d, c}).reason, Reason.None)
	r := step(t, &s, Unblock{a, ur})
	testing.expect(t, r.reason == .None && r.changed && r.revision == ur + 1)
	testing.expect_value(t, s.tasks[find_task(&s, a)].status, Status.Todo)
}

@(test)
cancelled_leaf_blocks_and_finishing_the_leaf_frees :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	a := spawn(t, &s, .Task, "a")
	b := spawn(t, &s, .Task, "b")
	c := spawn(t, &s, .Task, "c")
	testing.expect_value(t, depend(t, &s, a, b), Reason.None)
	testing.expect_value(t, depend(t, &s, b, c), Reason.None)
	testing.expect_value(t, move_to(t, &s, c, .Cancelled), Reason.None)
	testing.expect(t, same_ids(blockers_of(t, &s, a), []Task_ID{b, c}))
	testing.expect_value(t, move_to(t, &s, a, .Todo), Reason.Unsatisfied_Dependency)
	testing.expect_value(t, move_to(t, &s, a, .In_Progress), Reason.Unsatisfied_Dependency)
	// Leaving work unstarted stays allowed.
	testing.expect_value(t, move_to(t, &s, a, .Blocked), Reason.None)
	testing.expect_value(t, move_to(t, &s, a, .Cancelled), Reason.None)
	// Finishing in order frees the dependent.
	e := spawn(t, &s, .Task, "e")
	f := spawn(t, &s, .Task, "f")
	testing.expect_value(t, depend(t, &s, e, f), Reason.None)
	testing.expect_value(t, move_to(t, &s, e, .Todo), Reason.Unsatisfied_Dependency)
	finish_task(t, &s, f)
	testing.expect(t, same_ids(blockers_of(t, &s, e), nil))
	testing.expect_value(t, move_to(t, &s, e, .Todo), Reason.None)
}

@(test)
done_is_gated_for_work_already_in_progress :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	a := spawn(t, &s, .Task, "a")
	b := spawn(t, &s, .Task, "b")
	testing.expect_value(t, move_to(t, &s, a, .In_Progress), Reason.None)
	// A prerequisite added later never rewrites the past.
	testing.expect_value(t, depend(t, &s, a, b), Reason.None)
	testing.expect_value(t, s.tasks[find_task(&s, a)].status, Status.In_Progress)
	testing.expect_value(t, move_to(t, &s, a, .Done), Reason.Unsatisfied_Dependency)
	testing.expect_value(t, move_to(t, &s, a, .Waiting_User), Reason.None)
	testing.expect_value(t, move_to(t, &s, a, .In_Progress), Reason.Unsatisfied_Dependency)
	finish_task(t, &s, b)
	testing.expect_value(t, move_to(t, &s, a, .In_Progress), Reason.None)
	testing.expect_value(t, move_to(t, &s, a, .Done), Reason.None)
}

@(test)
dependency_edits_change_only_the_board_version :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	a := spawn(t, &s, .Task, "a")
	b := spawn(t, &s, .Task, "b")
	ra, rb, ea := rev_of(&s, a), rev_of(&s, b), s.tasks[find_task(&s, a)].edit_version
	v := s.version
	r := step(t, &s, Add_Dependency{T(DEMO), a, b})
	testing.expect(t, r.changed && r.version == v + 1 && s.version == v + 1)
	testing.expect(t, rev_of(&s, a) == ra && rev_of(&s, b) == rb && s.tasks[find_task(&s, a)].edit_version == ea)
	// A stale expected version wins before anything else.
	stale := apply(&s, v, Remove_Dependency{T(DEMO), a, b})
	testing.expect_value(t, stale.reason, Reason.Stale_Version)
	testing.expect_value(t, len(s.deps), 1)
	// A no-op never exists for these edits, so an overflowing board is refused.
	s.version = max(u64)
	of := apply(&s, s.version, Remove_Dependency{T(DEMO), a, b})
	testing.expect_value(t, of.reason, Reason.Overflow)
	testing.expect_value(t, len(s.deps), 1)
}

@(test)
malformed_graphs_fail_strict_reads_and_edits :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	p := spawn(t, &s, .Project, "root")
	a := spawn(t, &s, .Task, "a", p)
	b := spawn(t, &s, .Task, "b", a)
	c := spawn(t, &s, .Task, "c", b)
	// The cycle lies below the requested cut.
	ci := find_task(&s, p)
	s.tasks[ci].count = 1
	s.tasks[ci].locations[0] = Location{c, 0, true}
	_, why := tree(&s, a, 0, context.temp_allocator)
	testing.expect_value(t, why, Reason.Corrupt_Graph)
	before := state_digest(&s)
	r := apply(&s, s.version, Retitle{a, "other"})
	testing.expect_value(t, r.reason, Reason.Corrupt_Graph)
	testing.expect_value(t, state_digest(&s), before)
	// Diagnostic reads still show the damaged board.
	_, lwhy := list(&s, T(DEMO), nil, context.temp_allocator)
	testing.expect_value(t, lwhy, Reason.None)

	s2 := state_init()
	defer state_release(&s2)
	x := step(t, &s2, Create{topic = T(DEMO), kind = .Task, title = "x"}).task
	y := step(t, &s2, Create{topic = T(DEMO), kind = .Task, title = "y"}).task
	// Missing parent and duplicate primary.
	s2.tasks[find_task(&s2, x)].locations[0].parent = 99
	_, mwhy := tree(&s2, y, 1, context.temp_allocator)
	testing.expect_value(t, mwhy, Reason.Corrupt_Graph)
	s2.tasks[find_task(&s2, x)].locations[0].parent = 1
	ti := find_task(&s2, y)
	s2.tasks[ti].locations[1] = Location{x, 5, true}
	s2.tasks[ti].count = 2
	_, dwhy := tree(&s2, x, 1, context.temp_allocator)
	testing.expect_value(t, dwhy, Reason.Corrupt_Graph)
	s2.tasks[ti].count = 1
	// Dangling, unsorted and cyclic prerequisite tables.
	append(&s2.deps, Dependency{x, 99})
	_, pwhy := dependencies(&s2, x, context.temp_allocator)
	testing.expect_value(t, pwhy, Reason.Corrupt_Graph)
	clear(&s2.deps)
	append(&s2.deps, Dependency{x, y}, Dependency{y, x})
	_, cwhy := dependencies(&s2, x, context.temp_allocator)
	testing.expect_value(t, cwhy, Reason.Corrupt_Graph)
	clear(&s2.deps)
	append(&s2.deps, Dependency{y, x}, Dependency{x, y})
	_, uwhy := dependencies(&s2, x, context.temp_allocator)
	testing.expect_value(t, uwhy, Reason.Corrupt_Graph)
	before2 := state_digest(&s2)
	testing.expect_value(t, apply(&s2, s2.version, Retitle{x, "z"}).reason, Reason.Corrupt_Graph)
	testing.expect_value(t, state_digest(&s2), before2)
	clear(&s2.deps)
}

@(test)
prerequisite_table_is_bounded_and_cloned :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	ids: [92]Task_ID
	for i in 0 ..< len(ids) {ids[i] = spawn(t, &s, .Task, "n")}
	for i in 0 ..< len(ids) {
		for j in i + 1 ..< len(ids) {
			if len(s.deps) < MAX_DEPS {append(&s.deps, Dependency{ids[i], ids[j]})}
		}
	}
	testing.expect_value(t, len(s.deps), MAX_DEPS)
	testing.expect_value(t, depend(t, &s, ids[90], ids[91]), Reason.Table_Full)
	testing.expect_value(t, step(t, &s, Remove_Dependency{T(DEMO), ids[0], ids[1]}).reason, Reason.None)
	testing.expect_value(t, depend(t, &s, ids[90], ids[91]), Reason.None)
	c, ok := state_clone(&s)
	testing.expect(t, ok)
	testing.expect_value(t, state_digest(&c), state_digest(&s))
	testing.expect_value(t, len(c.deps), MAX_DEPS)
	ordered_remove(&c.deps, 0)
	testing.expect(t, state_digest(&c) != state_digest(&s))
	state_release(&c)

	handover_clone_is_whole_or_empty(t)
}

// Denies one allocation or growth, counted from one, or with sticky that one and
// every later one.
// lifetime: the test owns it and backing for the whole clone and its release.
@(private = "file")
Denied :: struct {
	backing:        mem.Allocator,
	calls, fail_at: int,
	sticky:         bool,
}

@(private = "file")
denied_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	d := (^Denied)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		d.calls += 1
		if d.calls == d.fail_at || (d.sticky && d.calls > d.fail_at) {return nil, .Out_Of_Memory}
	}
	return d.backing.procedure(d.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Every reserve and entry allocation is denied: three arrays, a payload and a
// finding for each of two entries and a reason for each of two sessions.
@(private = "file")
handover_clone_is_whole_or_empty :: proc(t: ^testing.T) {
	ALLOCATIONS :: 9
	src: Handover
	defer handover_release(&src, context.allocator)
	src.bound, src.next_attempt, src.last_at = true, 7, 11
	// Room first: a refused append would strand a payload, finding or reason
	// outside the arrays that the release walks.
	room := reserve(&src.log, 2) == nil && reserve(&src.tasks, 2) == nil && reserve(&src.sessions, 2) == nil
	if !testing.expect(t, room) {return}
	for i in 0 ..< 2 {
		req := Request{action = .Assign, topic = T(DEMO), task = Task_ID(i + 1), payload = transmute([]u8)string("payload"), finding = "finding"}
		entry, made := entry_make(req, Signature{0 = u8(i + 1)}, context.allocator)
		if !testing.expect(t, made) {return}
		append(&src.log, entry)
		append(&src.tasks, Managed{task = Task_ID(i + 1), generation = u64(i + 3)})
		session, noted := session_entry_make(Session_Intent{task = Task_ID(i + 1), reason = "reason"}, Signature{0 = u8(i + 5)}, u64(i + 9), context.allocator)
		if !testing.expect(t, noted) {return}
		append(&src.sessions, session)
	}
	if !testing.expect(t, len(src.log) == 2 && len(src.tasks) == 2 && len(src.sessions) == 2) {return}

	for sticky in ([2]bool{false, true}) {
		for fail_at in 1 ..= ALLOCATIONS + 1 {
			tracking: mem.Tracking_Allocator
			mem.tracking_allocator_init(&tracking, context.allocator)
			defer mem.tracking_allocator_destroy(&tracking)
			tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
			denied := Denied{backing = mem.tracking_allocator(&tracking), fail_at = fail_at, sticky = sticky}
			allocator := mem.Allocator{denied_proc, &denied}
			dst: Handover
			cloned := handover_clone(&src, &dst, allocator)
			testing.expect_value(t, cloned, fail_at > ALLOCATIONS)
			if !cloned {
				testing.expect(t, dst.log == nil && dst.tasks == nil && dst.sessions == nil && !dst.bound)
			} else {
				testing.expect_value(t, denied.calls, ALLOCATIONS)
				testing.expect(t, dst.bound && dst.next_attempt == 7 && dst.last_at == 11)
				if testing.expect(t, len(dst.log) == 2 && len(dst.tasks) == 2 && len(dst.sessions) == 2) &&
				   testing.expect(t, len(src.log) == 2 && len(src.tasks) == 2 && len(src.sessions) == 2) {
					for i in 0 ..< 2 {
						testing.expect_value(t, dst.log[i].id, src.log[i].id)
						testing.expect_value(t, dst.log[i].sig, src.log[i].sig)
						testing.expect_value(t, string(dst.log[i].req.payload), "payload")
						testing.expect_value(t, dst.log[i].req.finding, "finding")
						testing.expect(t, raw_data(dst.log[i].req.payload) != raw_data(src.log[i].req.payload))
						testing.expect(t, raw_data(dst.log[i].req.finding) != raw_data(src.log[i].req.finding))
						testing.expect_value(t, dst.tasks[i].task, src.tasks[i].task)
						testing.expect_value(t, dst.tasks[i].generation, src.tasks[i].generation)
						testing.expect_value(t, dst.sessions[i].id, src.sessions[i].id)
						testing.expect_value(t, dst.sessions[i].at, src.sessions[i].at)
						testing.expect_value(t, dst.sessions[i].intent.reason, "reason")
						testing.expect(t, raw_data(dst.sessions[i].intent.reason) != raw_data(src.sessions[i].intent.reason))
					}
				}
				handover_release(&dst, allocator)
			}
			testing.expect_value(t, len(tracking.allocation_map), 0)
			testing.expect_value(t, len(tracking.bad_free_array), 0)
			// The source is untouched.
			if !testing.expect(t, len(src.log) == 2 && len(src.tasks) == 2 && len(src.sessions) == 2) {return}
			testing.expect_value(t, string(src.log[1].req.payload), "payload")
			testing.expect_value(t, src.sessions[1].intent.reason, "reason")
		}
	}
}

// ---- signed actions use the same predicate ---------------------------------

@(private = "file")
Actor :: struct {
	priv: ed25519.Private_Key,
	key:  Key,
}

@(private = "file")
actor_make :: proc(seed: u8) -> Actor {
	a: Actor
	raw: [32]u8
	for i in 0 ..< 32 {raw[i] = seed + u8(i)}
	_ = ed25519.private_key_set_bytes(&a.priv, raw[:])
	pub: ed25519.Public_Key
	ed25519.public_key_set_priv(&pub, &a.priv)
	ed25519.public_key_bytes(&pub, a.key[:])
	return a
}

@(private = "file")
signed_step :: proc(s: ^State, who: ^Actor, action: Action, task: Task_ID, worker, reviewer: Key) -> Result {
	ti := find_task(s, task)
	req := Request {
		action   = action,
		topic    = T(DEMO),
		task     = task,
		actor    = who.key,
		nonce    = [16]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16},
		device   = 7,
		inode    = 9,
		version  = s.version,
		revision = s.tasks[ti].revision,
		content  = task_content(&s.tasks[ti]),
		worker   = worker,
		reviewer = reviewer,
	}
	if mi := managed_index(&s.handover, task); mi >= 0 {
		m := s.handover.tasks[mi]
		req.generation, req.attempt, req.prev = m.generation, m.attempt, m.head
		if action == .Accept || action == .Reject {req.ref = m.delivery}
	}
	if action == .Deliver {req.payload = []u8{1, 2, 3}}
	canon := request_canonical(&req)
	defer delete(canon)
	sig: Signature
	ed25519.sign(&who.priv, canon, sig[:])
	before := state_digest(s)
	r := handover_apply(s, s.version, req, sig)
	if r.reason != .None {
		// A refused signed request leaves history and board untouched.
		if state_digest(s) != before {r.reason = .Corrupt}
	}
	return r
}

@(test)
signed_actions_check_transitive_readiness :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	s.handover.device, s.handover.inode = 7, 9
	owner, worker, reviewer := actor_make(1), actor_make(40), actor_make(80)
	a := spawn(t, &s, .Task, "a")
	b := spawn(t, &s, .Task, "b")
	c := spawn(t, &s, .Task, "c")
	finish_task(t, &s, b)
	testing.expect_value(t, move_to(t, &s, a, .Todo), Reason.None)
	testing.expect_value(t, depend(t, &s, a, b), Reason.None)
	testing.expect_value(t, depend(t, &s, b, c), Reason.None)
	// Assign through a Done bridge is blocked by the open prerequisite.
	r := signed_step(&s, &owner, .Assign, a, worker.key, reviewer.key)
	testing.expect_value(t, r.reason, Reason.Unsatisfied_Dependency)
	testing.expect(t, !s.handover.bound && len(s.handover.log) == 0)
	finish_task(t, &s, c)
	r = signed_step(&s, &owner, .Assign, a, worker.key, reviewer.key)
	testing.expect_value(t, r.reason, Reason.None)
	// Managed endpoints still accept metadata edits and keep their revision.
	rev := rev_of(&s, a)
	testing.expect_value(t, step(t, &s, Remove_Dependency{T(DEMO), a, b}).reason, Reason.None)
	testing.expect_value(t, depend(t, &s, a, b), Reason.None)
	testing.expect_value(t, rev_of(&s, a), rev)
	// The generic route stays closed.
	testing.expect_value(t, step(t, &s, Unblock{a, rev}).reason, Reason.Managed_Task)
	// A prerequisite added after assignment guards acceptance.
	e := spawn(t, &s, .Task, "e")
	testing.expect_value(t, depend(t, &s, a, e), Reason.None)
	testing.expect_value(t, signed_step(&s, &worker, .Deliver, a, {}, {}).reason, Reason.None)
	testing.expect_value(t, signed_step(&s, &reviewer, .Accept, a, {}, {}).reason, Reason.Unsatisfied_Dependency)
	finish_task(t, &s, e)
	testing.expect_value(t, signed_step(&s, &reviewer, .Accept, a, {}, {}).reason, Reason.None)
	testing.expect_value(t, s.tasks[find_task(&s, a)].status, Status.Done)
	// A new open prerequisite blocks a reopen but never the stored history.
	f := spawn(t, &s, .Task, "f")
	testing.expect_value(t, depend(t, &s, a, f), Reason.None)
	w2, r2 := actor_make(120), actor_make(160)
	testing.expect_value(t, signed_step(&s, &owner, .Reopen, a, w2.key, r2.key).reason, Reason.Unsatisfied_Dependency)
	testing.expect_value(t, handover_validate(&s), Reason.None)
	finish_task(t, &s, f)
	testing.expect_value(t, signed_step(&s, &owner, .Reopen, a, w2.key, r2.key).reason, Reason.None)
	testing.expect_value(t, handover_validate(&s), Reason.None)
}

// Signed entries need no temporary storage: with every temporary allocation
// refused each encoding stays complete, and a refused destination fails whole.
// Fixed request fields take 290 bytes, the delegation 156 and the session
// record 336, each plus its variable texts.
@(test)
signed_entries_are_complete_or_refused :: proc(t: ^testing.T) {
	payload, finding, reason: [MAX_TEXT]u8
	for i in 0 ..< MAX_TEXT {payload[i], finding[i], reason[i] = 'p', 'f', 'r'}
	name, named := name_make("worker")
	if !testing.expect(t, named) {return}
	plain := Request{action = .Deliver, topic = T(DEMO), task = 3, payload = payload[:], finding = string(finding[:])}
	delegated := plain
	delegated.delegation = Delegation{present = true, route = .Run, id = {0 = 9}, name = name, deadline = 7}
	session := Session_Intent{action = .Request, topic = T(DEMO), task = 3, run_id = 4, run_inode = 5, reason = string(reason[:])}
	wanted := [2]int{290 + len(DEMO) + 2 * MAX_TEXT, 290 + 156 + len(DEMO) + len("worker") + 2 * MAX_TEXT}

	none := Denied{backing = context.allocator, fail_at = 1, sticky = true}
	refused := mem.Allocator{denied_proc, &none}
	for request, i in ([2]Request{plain, delegated}) {
		req := request
		at: u64 = req.delegation.present ? 41 : 0
		canon := request_canonical(&req, context.allocator)
		defer delete(canon)
		if !testing.expect_value(t, len(canon), wanted[i]) {return}
		actor := actor_make(u8(i + 1))
		req.actor = actor.key
		signed := request_canonical(&req, context.allocator)
		defer delete(signed)
		sig: Signature
		ed25519.sign(&actor.priv, signed, sig[:])
		// The reference identifier is SHA-256 over these bytes, the signature
		// and, for a delegated entry, the little endian second.
		reference := make([dynamic]u8, 0, len(signed) + len(sig) + 8)
		defer delete(reference)
		append(&reference, ..signed)
		append(&reference, ..sig[:])
		if req.delegation.present {append(&reference, 41, 0, 0, 0, 0, 0, 0, 0)}
		parsed, parsed_ok := request_parse(signed)
		testing.expect(t, parsed_ok && request_matches(&parsed, signed))
		testing.expect(t, !request_matches(&parsed, signed[:len(signed) - 1]))
		{
			context.temp_allocator = refused
			testing.expect_value(t, entry_id(&req, sig, at), sha256(reference[:]))
			testing.expect(t, signature_ok(&req, sig))
			testing.expect(t, request_canonical(&req, refused) == nil)
			short := make([]u8, len(signed) - 1)
			defer delete(short)
			_, fits := request_write(&req, short)
			testing.expect(t, !fits)
		}
		// Payload, then finding: each refusal is clean and leaves the source.
		for fail_at in 1 ..= 3 {
			tracking: mem.Tracking_Allocator
			mem.tracking_allocator_init(&tracking, context.allocator)
			defer mem.tracking_allocator_destroy(&tracking)
			denial := Denied{backing = mem.tracking_allocator(&tracking), fail_at = fail_at, sticky = true}
			context.temp_allocator = refused
			entry, made := entry_make(req, sig, mem.Allocator{denied_proc, &denial}, at)
			testing.expect_value(t, made, fail_at == 3)
			if made {
				testing.expect_value(t, entry.id, sha256(reference[:]))
				entry_release(&entry, mem.Allocator{denied_proc, &denial})
			}
			testing.expect_value(t, len(tracking.allocation_map), 0)
			testing.expect_value(t, len(req.payload), MAX_TEXT)
		}
	}

	// A repeat is recognised from complete requests only.
	s := state_init()
	defer state_release(&s)
	entry, made := entry_make(delegated, Signature{0 = 1}, s.allocator, 41)
	if !testing.expect(t, made) {return}
	if _, err := append(&s.handover.log, entry); !testing.expect(t, err == nil) {
		entry_release(&entry, s.allocator)
		return
	}
	other := delegated
	other.finding = "other"
	{
		context.temp_allocator = refused
		same := delegated
		r, found := repeated(&s, &same, Signature{0 = 1})
		testing.expect(t, found && r.replayed && r.reason == .None)
		r, found = repeated(&s, &other, Signature{0 = 1})
		testing.expect(t, found && !r.replayed && r.reason == .Conflict)
	}

	canon := session_canonical(&session, context.allocator)
	defer delete(canon)
	if !testing.expect_value(t, len(canon), 336 + len(DEMO) + MAX_TEXT) {return}
	reference := make([dynamic]u8, 0, len(canon) + 64)
	defer delete(reference)
	append(&reference, ..canon)
	sig := Signature{0 = 2}
	append(&reference, ..sig[:])
	full := sha256(reference[:])
	want_id: Request_ID
	copy(want_id[:], full[:16])
	testing.expect(t, session_matches(&session, canon) && !session_matches(&session, canon[1:]))
	context.temp_allocator = refused
	testing.expect_value(t, session_request_id(&session, sig), want_id)
	testing.expect(t, session_canonical(&session, refused) == nil)
	denial := Denied{backing = context.allocator, fail_at = 1, sticky = true}
	_, noted := session_entry_make(session, sig, 9, mem.Allocator{denied_proc, &denial})
	testing.expect(t, !noted)
}

// The signed task digest covers every field in a fixed order, short and long,
// with no temporary storage.
@(test)
task_content_covers_the_whole_task :: proc(t: ^testing.T) {
	long: [MAX_TEXT]u8
	for i in 0 ..< MAX_TEXT {long[i] = 't'}
	none := Denied{backing = context.allocator, fail_at = 1, sticky = true}
	for title in ([2]string{"x", string(long[:])}) {
		task := Task{id = 0x0102, topic = T(DEMO), kind = .Task, status = .Todo, revision = 5, edit_version = 6, title = title}
		// id, topic length and bytes, kind, status, revision, edit version,
		// title length and bytes; integers little endian.
		wire := make([dynamic]u8, 0, 64 + len(DEMO) + len(title))
		defer delete(wire)
		append(&wire, 2, 1, 0, 0, 0, 0, 0, 0)
		append(&wire, u8(len(DEMO)))
		append(&wire, DEMO)
		append(&wire, u8(Kind.Task), u8(Status.Todo))
		append(&wire, 5, 0, 0, 0, 0, 0, 0, 0)
		append(&wire, 6, 0, 0, 0, 0, 0, 0, 0)
		append(&wire, u8(len(title)), u8(len(title) >> 8), 0, 0)
		append(&wire, title)
		context.temp_allocator = mem.Allocator{denied_proc, &none}
		base := task_content(&task)
		testing.expect_value(t, base, sha256(wire[:]))
		changed: [7]Task
		for &other in changed {other = task}
		changed[0].id += 1
		changed[1].topic = T("topic:other")
		changed[2].kind = .Folder
		changed[3].status = .Done
		changed[4].revision += 1
		changed[5].edit_version += 1
		changed[6].title = title[1:]
		for &other in changed {testing.expect(t, task_content(&other) != base)}
	}
}

@(private = "file")
wire_name :: proc(c: u8, n: int) -> (out: ta.Text) {
	out.n = u8(n)
	for i in 0 ..< n {out.b[i] = c}
	return
}

@(private = "file")
put_u64 :: proc(out: ^[dynamic]u8, v: u64) {
	for i in 0 ..< 8 {append(out, u8(v >> (8 * u64(i))))}
}

@(private = "file")
put_text :: proc(out: ^[dynamic]u8, v: ta.Text) {
	local := v
	append(out, local.n)
	append(out, ..local.b[:int(local.n)])
}

// The stored attempt layout, written here independently of the walker.
@(private = "file")
attempt_vector :: proc(out: ^[dynamic]u8, r: ta.Record) {
	local := r
	src := &local.source
	put_text(out, src.topic)
	for v in ([3]u64{src.task, src.revision, src.edit_version}) {put_u64(out, v)}
	append(out, ..src.content[:])
	put_u64(out, src.device)
	put_u64(out, src.inode)
	for v in ([3]ta.Text{src.handover, src.source_attempt, src.source_session}) {put_text(out, v)}
	for v in ([3]u64{src.generation, src.fence, src.superseded}) {put_u64(out, v)}
	for v in ([3]ta.Text{src.workflow, src.resume_step, src.outcome}) {put_text(out, v)}
	append(out, u8(src.open_claim ? 1 : 0), u8(src.live_lease ? 1 : 0))
	for list in ([3]^ta.List{&src.required, &src.deliverables, &src.prior}) {
		append(out, list.n)
		for i in 0 ..< int(list.n) {put_text(out, list.at[i])}
	}
	append(out, ..src.digest[:])
	for v in ([5]ta.Text{local.attempt, local.session, local.decision, local.actor, local.host}) {put_text(out, v)}
	for v in ([3]u64{local.hops, local.generation, local.fence}) {put_u64(out, v)}
	append(out, u8(local.phase))
	for v in ([3]u64{local.reserved_ms, local.authorized_ms, local.expiry_ms}) {put_u64(out, v)}
	append(out, ..local.verifier[:])
	append(out, ..local.receipt.verifier[:])
	rc := &local.receipt
	for v in ([4]u64{rc.old_fence, rc.expiry_ms, rc.successor, rc.revision}) {put_u64(out, v)}
	append(out, rc.disposition)
	append(out, ..rc.payload[:])
	put_u64(out, rc.settled_ms)
}

// The digest of a new board whose only content is these attempt vectors.
@(private = "file")
attempt_board_digest :: proc(wires: [][]u8) -> u64 {
	h: u64 = 0xcbf29ce484222325
	byte_of :: proc(h: ^u64, b: u8) {h^ = (h^ ~ u64(b)) * 0x100000001b3}
	word :: proc(h: ^u64, v: u64) {
		for i in 0 ..< 8 {h^ = (h^ ~ ((v >> (8 * u64(i))) & 0xff)) * 0x100000001b3}
	}
	empty: State
	// version and the three next identifiers
	for v in ([4]u64{0, 1, 1, 1}) {word(&h, v)}
	word(&h, 0) // externals
	word(&h, 0) // unbound
	for _ in 0 ..< len(empty.handover.nonce) {word(&h, 0)}
	word(&h, 0) // log
	word(&h, 0) // sessions
	word(&h, u64(len(wires)))
	for wire in wires {
		word(&h, u64(len(wire)))
		for b in wire {byte_of(&h, b)}
	}
	return h
}

// Every attempt field enters the board digest with temporary storage refused,
// for a short record and for the longest one the limits allow.
@(test)
attempt_digest_covers_whole_records_without_temporary_storage :: proc(t: ^testing.T) {
	short, full: ta.Record
	short.source.topic = wire_name('t', 1)
	short.attempt = wire_name('a', 1)
	short.receipt.settled_ms = 3

	src := &full.source
	src.topic, src.handover = wire_name('a', ta.MAX_ID), wire_name('b', ta.MAX_ID)
	src.source_attempt, src.source_session = wire_name('c', ta.MAX_ID), wire_name('d', ta.MAX_ID)
	src.workflow, src.resume_step = wire_name('e', ta.MAX_ID), wire_name('f', ta.MAX_ID)
	src.outcome = wire_name('g', ta.MAX_ID)
	for list, i in ([3]^ta.List{&src.required, &src.deliverables, &src.prior}) {
		list.n = ta.MAX_LIST
		for j in 0 ..< ta.MAX_LIST {list.at[j] = wire_name(u8('h' + i), ta.MAX_ID)}
	}
	src.task, src.revision, src.edit_version, src.device, src.inode = 11, 12, 13, 14, 15
	src.generation, src.fence, src.superseded = 16, 17, 18
	src.open_claim, src.live_lease = true, true
	src.content, src.digest = ta.Digest{0 = 1, 31 = 2}, ta.Digest{0 = 3, 31 = 4}
	full.attempt, full.session = wire_name('k', ta.MAX_ID), wire_name('l', ta.MAX_ID)
	full.decision, full.actor, full.host = wire_name('m', ta.MAX_ID), wire_name('n', ta.MAX_ID), wire_name('o', ta.MAX_ID)
	full.hops, full.generation, full.fence = 19, 20, 21
	full.phase = .Settled
	full.reserved_ms, full.authorized_ms, full.expiry_ms = 22, 23, 24
	full.verifier = ta.Digest{0 = 5, 31 = 6}
	full.receipt = ta.Receipt{verifier = ta.Digest{0 = 7}, old_fence = 25, expiry_ms = 26, successor = 27, revision = 28, disposition = 1, payload = ta.Digest{31 = 8}, settled_ms = 29}

	s := state_init()
	defer state_release(&s)
	if _, err := append(&s.attempts, short, full); !testing.expect(t, err == nil) {return}

	first, second := make([dynamic]u8, 0, 8192), make([dynamic]u8, 0, 8192)
	defer delete(first)
	defer delete(second)
	attempt_vector(&first, short)
	attempt_vector(&second, full)
	testing.expect_value(t, len(second), 4963)
	want := attempt_board_digest({first[:], second[:]})

	none := Denied{backing = context.allocator, fail_at = 1, sticky = true}
	got: u64
	{
		context.temp_allocator = mem.Allocator{denied_proc, &none}
		got = state_digest(&s)
	}
	testing.expect_value(t, got, want)
	testing.expect(t, s.attempts[0] == short && s.attempts[1] == full)

	// The last field of the longest record still counts.
	s.attempts[1].receipt.settled_ms += 1
	clear(&second)
	attempt_vector(&second, s.attempts[1])
	{
		context.temp_allocator = mem.Allocator{denied_proc, &none}
		got = state_digest(&s)
	}
	testing.expect(t, got != want)
	testing.expect_value(t, got, attempt_board_digest({first[:], second[:]}))
}
