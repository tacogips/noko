#+test
package gcsweep

import "core:mem"
import "core:testing"

@(private = "file")
NOW_S :: i64(1000 * 86_400)
@(private = "file")
OLD :: NOW_S - 40 * 86_400

@(private = "file")
rules :: proc(limits := Limits{has_age = true, age_days = 30}, kind := Byte_Kind.Results) -> Family_Rules {
	return {limits = limits, kind = kind, now_s = NOW_S}
}

@(private = "file")
session :: proc(id: string, bytes: u64, root := "", parent := "", status := Status.Completed, updated := OLD) -> Session {
	return {
		id = id,
		root = root if root != "" else id,
		parent = parent,
		workflow = "w",
		status = status,
		consistent = true,
		has_time = true,
		updated_s = updated,
		result_bytes = bytes,
	}
}

@(private = "file")
Expect :: struct {
	root:   string,
	bytes:  u64,
	reason: Reason,
}

@(test)
families_protect_as_a_whole :: proc(t: ^testing.T) {
	bad := session("bad", 1)
	bad.consistent = false
	kept_child := session("kc", 1, root = "keeper", parent = "keeper")
	kept_child.workflow = "kept"
	sessions := [?]Session {
		session("done", 5),
		session("child", 2, root = "done", parent = "done", status = .Failed, updated = OLD + 1),
		session("run", 1),
		session("live", 1, root = "run", parent = "run", status = .Running),
		session("orphan", 1, root = "gone", parent = "gone"),
		session("cyc-a", 1, root = "cyc-a", parent = "cyc-b"),
		session("cyc-b", 1, root = "cyc-a", parent = "cyc-a"),
		session("r1", 1),
		session("r2", 1),
		session("mid", 1, root = "r1", parent = "r2"),
		bad,
		session("keeper", 1),
		kept_child,
		session("future", 1, updated = NOW_S + 1),
	}
	r := rules()
	kept := [?]string{"kept"}
	r.kept = kept[:]
	planned, ok := family_plan(sessions[:], nil, r, FAMILY_WORK_LIMIT)
	testing.expect(t, ok)
	defer family_plan_destroy(&planned)
	expected := [?]Expect {
		{"done", 7, .None},
		{"bad", 1, .Unresolved_Lineage},
		{"cyc-a", 2, .Unresolved_Lineage},
		{"future", 1, .Unknown_Or_Future_Timestamp},
		{"gone", 1, .Unresolved_Lineage},
		{"keeper", 2, .Kept_Workflow},
		{"r1", 3, .Unresolved_Lineage},
		{"run", 2, .Nonterminal_Or_Conflicting_Status},
	}
	testing.expect_value(t, len(planned.families), len(expected))
	for want, i in expected {
		if i >= len(planned.families) {break}
		f := planned.families[i]
		testing.expect_value(t, f.root, want.root)
		testing.expect_value(t, f.bytes, want.bytes)
		testing.expect_value(t, f.protection, want.reason)
		testing.expect_value(t, f.selected, want.reason == .None)
	}
	testing.expect_value(t, planned.totals.selected_count, 1)
	testing.expect_value(t, planned.totals.before, u64(19))
	testing.expect_value(t, planned.totals.remaining, u64(12))
	// Members of a family are listed in id order.
	if len(planned.families) > 0 {
		f := planned.families[0]
		testing.expect_value(t, f.count, 2)
		testing.expect_value(t, sessions[planned.order[f.first]].id, "child")
		testing.expect_value(t, sessions[planned.order[f.first + 1]].id, "done")
	}
}

@(test)
links_out_of_a_family_protect_both_sides :: proc(t: ^testing.T) {
	sessions := [?]Session {
		session("a", 1),
		session("ac", 1, root = "a", parent = "a"),
		session("b", 1),
	}
	Case :: struct {
		link: Link,
		a, b: Reason,
	}
	for c in ([?]Case {
		{{"a", "ac"}, .None, .None},
		{{"a", "b"}, .Pinned, .Pinned},
		{{"ac", "nowhere"}, .Pinned, .None},
		{{"nowhere", "b"}, .None, .Pinned},
	}) {
		links := [?]Link{c.link}
		planned, ok := family_plan(sessions[:], links[:], rules(), FAMILY_WORK_LIMIT)
		testing.expect(t, ok)
		defer family_plan_destroy(&planned)
		testing.expect_value(t, len(planned.families), 2)
		for f in planned.families {
			testing.expect_value(t, f.protection, c.a if f.root == "a" else c.b)
		}
	}
}

@(test)
selection_is_oldest_first_and_bounded :: proc(t: ^testing.T) {
	day :: i64(86_400)
	sessions := [?]Session {
		session("z", 30, updated = NOW_S - 7 * day),
		session("x", 10, updated = NOW_S - 9 * day),
		session("y", 20, updated = NOW_S - 8 * day),
	}
	planned, ok := family_plan(sessions[:], nil, rules({has_bytes = true, bytes = 35}), FAMILY_WORK_LIMIT)
	testing.expect(t, ok)
	testing.expect_value(t, planned.totals.selected_count, 2)
	testing.expect_value(t, planned.totals.remaining, u64(30))
	if len(planned.families) == 3 {
		testing.expect_value(t, planned.families[0].root, "x")
		testing.expect(t, planned.families[0].selected && planned.families[1].selected && !planned.families[2].selected)
	} else {
		testing.fail_now(t, "three families expected")
	}
	family_plan_destroy(&planned)

	limited, limited_ok := family_plan(sessions[:], nil, rules({has_bytes = true, bytes = 35}), 1)
	testing.expect(t, limited_ok)
	testing.expect_value(t, limited.totals.selected_count, 1)
	testing.expect_value(t, limited.totals.remaining, u64(50))
	testing.expect(t, limited.totals.work_limit_reached)
	family_plan_destroy(&limited)

	ties := [?]Session{session("b", 10), session("a", 10)}
	tied, tied_ok := family_plan(ties[:], nil, rules({has_bytes = true, bytes = 10}), FAMILY_WORK_LIMIT)
	testing.expect(t, tied_ok)
	testing.expect_value(t, tied.totals.selected_count, 1)
	if len(tied.families) == 2 {
		testing.expect_value(t, tied.families[0].root, "a")
		testing.expect(t, tied.families[0].selected && !tied.families[1].selected)
	}
	family_plan_destroy(&tied)

	edge := [?]Session {
		session("at", 1, updated = NOW_S - 30 * day),
		session("young", 1, updated = NOW_S - 30 * day + 1),
	}
	aged, aged_ok := family_plan(edge[:], nil, rules(), FAMILY_WORK_LIMIT)
	testing.expect(t, aged_ok)
	testing.expect_value(t, aged.totals.selected_count, 1)
	for f in aged.families {testing.expect_value(t, f.selected, f.root == "at")}
	family_plan_destroy(&aged)
}

// An allocator that fails after `left` allocations.
@(private = "file")
Failing :: struct {
	left:    int,
	backing: mem.Allocator,
}

@(private = "file")
failing_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Failing)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left <= 0 {return nil, .Out_Of_Memory}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
bad_accounting_fails :: proc(t: ^testing.T) {
	twice := [?]Session{session("a", 1), session("a", 1)}
	_, duplicated := family_plan(twice[:], nil, rules(), FAMILY_WORK_LIMIT)
	testing.expect(t, !duplicated)
	huge := [?]Session{session("a", MAX_FAMILY_BYTES), session("b", 1)}
	_, overflowed := family_plan(huge[:], nil, rules(), FAMILY_WORK_LIMIT)
	testing.expect(t, !overflowed)
	together := [?]Session{session("a", MAX_FAMILY_BYTES), session("b", 1, root = "a", parent = "a")}
	_, joined := family_plan(together[:], nil, rules(), FAMILY_WORK_LIMIT)
	testing.expect(t, !joined)

	full := session("full", 0)
	full.message_bytes = 5
	messages := [?]Session{session("empty", 9), session("held", 9, status = .Running), full}
	planned, ok := family_plan(messages[:], nil, rules(kind = .Messages), FAMILY_WORK_LIMIT)
	testing.expect(t, ok)
	testing.expect_value(t, len(planned.families), 2)
	testing.expect_value(t, planned.totals.before, u64(5))
	testing.expect_value(t, planned.totals.protected[.Nonterminal_Or_Conflicting_Status], u64(1))
	family_plan_destroy(&planned)

	// Every failed allocation gives no plan and leaks nothing.
	succeeded := false
	for left in 0 ..< 32 {
		state := Failing{left, context.allocator}
		partial, partial_ok := family_plan(messages[:], nil, rules(), FAMILY_WORK_LIMIT, {failing_proc, &state})
		if partial_ok {
			succeeded = true
			family_plan_destroy(&partial)
		}
	}
	testing.expect(t, succeeded)
}

@(test)
admission_refuses_every_difference :: proc(t: ^testing.T) {
	planned := [?]Session{session("p", 5), session("pc", 2, root = "p", parent = "p")}
	base := Family_Request {
		mode      = .Apply,
		locked    = true,
		planned   = planned[:],
		fresh     = planned[:],
		rules     = rules(),
		remaining = 7,
	}
	testing.expect_value(t, admit_family(base), Verdict.Committed)
	r := base
	r.mode = .Preview
	testing.expect_value(t, admit_family(r), Verdict.Preview)
	r = base
	r.locked = false
	testing.expect_value(t, admit_family(r), Verdict.Execution_Locked)

	changes := [?]proc(s: ^Session) {
		proc(s: ^Session) {s.id = "pd"},
		proc(s: ^Session) {s.root = "q"},
		proc(s: ^Session) {s.parent = "q"},
		proc(s: ^Session) {s.workflow = "v"},
		proc(s: ^Session) {s.status = .Failed},
		proc(s: ^Session) {s.consistent = false},
		proc(s: ^Session) {s.has_time = false},
		proc(s: ^Session) {s.updated_s += 1},
		proc(s: ^Session) {s.result_bytes += 1},
		proc(s: ^Session) {s.message_bytes += 1},
		proc(s: ^Session) {s.hazards += {.Pinned}},
		proc(s: ^Session) {s.orphan = true},
	}
	for change, i in changes {
		fresh := planned
		change(&fresh[1])
		r = base
		r.fresh = fresh[:]
		testing.expectf(t, admit_family(r) == .Changed_During_Admission, "change %d was admitted", i)
	}
	r = base
	r.fresh = planned[:1]
	testing.expect_value(t, admit_family(r), Verdict.Changed_During_Admission)
	more := [?]Session{planned[0], planned[1], session("pz", 1, root = "p", parent = "p")}
	r = base
	r.fresh = more[:]
	testing.expect_value(t, admit_family(r), Verdict.Changed_During_Admission)
	outside := [?]Link{{"pc", "elsewhere"}}
	r = base
	r.links = outside[:]
	testing.expect_value(t, admit_family(r), Verdict.Changed_During_Admission)
}
