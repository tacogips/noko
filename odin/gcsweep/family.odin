// Whole session families: grouping, protection, selection and the last check
// before one family is deleted. Pure: nothing here reads or removes anything.
package gcsweep

import "core:mem"
import "core:slice"

Byte_Kind :: enum u8 {
	Results,
	Messages,
}

// One stored session. Every string is borrowed for the call.
Session :: struct {
	id, root, parent, workflow:  string, // an empty parent means a root session
	status:                      Status,
	consistent:                  bool, // header and columns agree and the id is safe
	has_time:                    bool,
	updated_s:                   i64,
	result_bytes, message_bytes: u64,
	hazards:                     bit_set[Hazard],
	orphan:                      bool, // only messages are left of a retired session
}

// One nested invocation.
Link :: struct {
	parent, child: string,
}

Family :: struct {
	root:                 string, // borrowed
	first, count:         int, // range in Family_Plan.order
	updated_s:            i64,
	bytes, message_bytes: u64,
	protection:           Reason,
	selected:             bool,
}

Family_Plan :: struct {
	order:     []int, // positions of sessions, grouped by family, id order inside
	families:  []Family, // eligible oldest first, then protected by root id
	totals:    Plan,
	allocator: mem.Allocator,
	// The whole allocation behind `families`, kept for release.
	storage:   []Family,
}

Family_Rules :: struct {
	limits: Limits,
	kind:   Byte_Kind,
	kept:   []string, // ignored for Messages, as in Rust
	now_s:  i64,
}

// Fault controls for the gate only. Release builds never define them.
RECHECK_MUTANT :: #config(GCSWEEP_MUTANT_RECHECK, false)
MEMBER_MUTANT :: #config(GCSWEEP_MUTANT_MEMBER, false)

@(private)
REASON_RANK := [Reason]u8 {
	.Kept_Workflow                     = 1,
	.Unresolved_Lineage                = 2,
	.Nonterminal_Or_Conflicting_Status = 3,
	.Unknown_Or_Future_Timestamp       = 4,
	.Concurrency_Lease                 = 5,
	.External_Runtime_Ownership        = 6,
	.Pending_Handover                  = 7,
	.Pinned                            = 8,
	.Execution_Locked                  = 9,
	.None                              = 255,
	.Changed_During_Admission          = 255,
	.Hidden                            = 255,
	.Not_Regular_File                  = 255,
	.Ownership_Unverified              = 255,
	.Symlink                           = 255,
	.Within_Grace_Window               = 255,
}

// The protection of one member in report precedence order. Lineage is a
// property of the whole family and is applied by the caller.
@(private)
member_reason :: proc(s: Session, rules: Family_Rules) -> Reason {
	if .Kept_Workflow in s.hazards {return .Kept_Workflow}
	if rules.kind == .Results && slice.contains(rules.kept, s.workflow) {return .Kept_Workflow}
	if !s.consistent {return .Unresolved_Lineage}
	if s.status == .Running || s.status == .Paused || s.status == .Conflicting {
		return .Nonterminal_Or_Conflicting_Status
	}
	if !s.has_time || s.updated_s > rules.now_s {return .Unknown_Or_Future_Timestamp}
	if .Concurrency_Lease in s.hazards {return .Concurrency_Lease}
	if .Active_Task in s.hazards {return .External_Runtime_Ownership}
	if .Pending_Handover in s.hazards {return .Pending_Handover}
	if .Pinned in s.hazards || .Live_Reference in s.hazards {return .Pinned}
	if .Busy_Lock in s.hazards {return .Execution_Locked}
	return .None
}

@(private)
worse :: proc(current: ^Reason, next: Reason) {
	if REASON_RANK[next] < REASON_RANK[current^] {current^ = next}
}

@(private)
Id_At :: struct {
	id: string,
	at: int,
}

@(private)
find_id :: proc(sorted: []Id_At, id: string) -> (int, bool) {
	low, high := 0, len(sorted)
	for low < high {
		mid := int(uint(low + high) >> 1)
		if sorted[mid].id < id {low = mid + 1} else {high = mid}
	}
	if low < len(sorted) && sorted[low].id == id {return sorted[low].at, true}
	return -1, false
}

@(private)
union_root :: proc(parents: []int, i: int) -> int {
	at := i
	for parents[at] != at {
		parents[at] = parents[parents[at]] // path halving
		at = parents[at]
	}
	return at
}

@(private)
family_less :: proc(a, b: Family) -> bool {
	protected_a, protected_b := a.protection != .None, b.protection != .None
	if protected_a != protected_b {return protected_b}
	if !protected_a && a.updated_s != b.updated_s {return a.updated_s < b.updated_s}
	return a.root < b.root
}

// Group sessions into whole families, protect and select them. One hazard on
// one member protects the whole family. A duplicate id or an overflowing byte
// sum fails the call. The cost is O((n + links) log n).
family_plan :: proc(
	sessions: []Session,
	links: []Link,
	rules: Family_Rules,
	work_limit: int,
	allocator := context.allocator,
) -> (plan_out: Family_Plan, ok: bool) {
	n := len(sessions)
	ids, ids_err := make([]Id_At, n, allocator)
	if ids_err != nil {return}
	defer delete(ids, allocator)
	parents, parents_err := make([]int, n, allocator)
	if parents_err != nil {return}
	defer delete(parents, allocator)
	// 0 unknown, 1 on the current walk, 2 reaches the root.
	reaches, reaches_err := make([]u8, n, allocator)
	if reaches_err != nil {return}
	defer delete(reaches, allocator)
	// Group number of each union root, plus one.
	group_of, group_err := make([]int, n, allocator)
	if group_err != nil {return}
	defer delete(group_of, allocator)

	for s, i in sessions {
		ids[i] = {s.id, i}
		parents[i] = i
	}
	slice.sort_by(ids, proc(a, b: Id_At) -> bool {return a.id < b.id})
	for i in 1 ..< n {
		if ids[i - 1].id == ids[i].id {return}
	}
	for s, i in sessions {
		for other in ([2]string{s.root, s.parent}) {
			if other == "" {continue}
			if at, found := find_id(ids, other); found {
				a, b := union_root(parents, i), union_root(parents, at)
				if a != b {parents[a] = b}
			}
		}
	}

	// Groups are numbered by their smallest id, and members are listed in id order.
	groups := 0
	for entry in ids {
		top := union_root(parents, entry.at)
		if group_of[top] == 0 {
			groups += 1
			group_of[top] = groups
		}
	}
	// `published` hands `order` and `storage` to the caller's plan.
	published := false
	order, order_err := make([]int, n, allocator)
	if order_err != nil {return}
	defer if !published {delete(order, allocator)}
	storage, storage_err := make([]Family, groups, allocator)
	if storage_err != nil {return}
	defer if !published {delete(storage, allocator)}
	families := storage
	for entry in ids {
		families[group_of[union_root(parents, entry.at)] - 1].count += 1
	}
	at := 0
	for &f in families {
		f.first = at
		at += f.count
		f.count = 0
	}
	for entry in ids {
		f := &families[group_of[union_root(parents, entry.at)] - 1]
		order[f.first + f.count] = entry.at
		f.count += 1
	}

	// A nested invocation that leaves a family protects both of its ends.
	for l in links {
		parent, parent_found := find_id(ids, l.parent)
		child, child_found := find_id(ids, l.child)
		parent_group, child_group := -1, -1
		if parent_found {parent_group = group_of[union_root(parents, parent)] - 1}
		if child_found {child_group = group_of[union_root(parents, child)] - 1}
		if parent_group == child_group {continue}
		if parent_group >= 0 {worse(&families[parent_group].protection, .Pinned)}
		if child_group >= 0 {worse(&families[child_group].protection, .Pinned)}
	}

	// Lineage, member protection and bytes.
	for &f in families {
		members := order[f.first:f.first + f.count]
		roots, root_at := 0, -1
		for m in members {
			s := sessions[m]
			if s.root == s.id && s.parent == "" {
				if roots == 0 {root_at = m}
				roots += 1
			}
		}
		f.root = sessions[root_at].id if roots > 0 else sessions[members[0]].root
		resolved := roots == 1
		for m in members {
			if sessions[m].root != f.root {resolved = false}
		}
		if resolved {
			reaches[root_at] = 2
			walks: for m in members {
				// Walk up to a member already known to reach the root.
				current := m
				for reaches[current] == 0 {
					reaches[current] = 1
					next, found := find_id(ids, sessions[current].parent)
					if !found {
						resolved = false
						break walks
					}
					current = next
				}
				// The walk met itself: a cycle.
				if reaches[current] == 1 {
					resolved = false
					break walks
				}
				walk := m
				for reaches[walk] == 1 {
					reaches[walk] = 2
					walk, _ = find_id(ids, sessions[walk].parent)
				}
			}
		}
		if !resolved {worse(&f.protection, .Unresolved_Lineage)}
		updated := min(i64)
		timed := false
		for m in members {
			s := sessions[m]
			if !MEMBER_MUTANT || s.id == f.root {worse(&f.protection, member_reason(s, rules))}
			if s.has_time {
				updated = max(updated, s.updated_s)
				timed = true
			}
			own := s.result_bytes if rules.kind == .Results else s.message_bytes
			if own > MAX_FAMILY_BYTES - f.bytes || s.message_bytes > MAX_FAMILY_BYTES - f.message_bytes {return}
			f.bytes += own
			f.message_bytes += s.message_bytes
		}
		f.updated_s = updated if timed else rules.now_s
	}

	// Protected families count, and an eligible empty message family is left out.
	if rules.kind == .Messages {
		kept := 0
		for f in families {
			if f.protection == .None && f.bytes == 0 {continue}
			families[kept] = f
			kept += 1
		}
		families = families[:kept]
	}
	slice.sort_by(families, family_less)

	candidates, cand_err := make([]Candidate, len(families), allocator)
	if cand_err != nil {return}
	defer delete(candidates, allocator)
	sum: u64
	for f, i in families {
		if f.bytes > MAX_FAMILY_BYTES - sum {return}
		sum += f.bytes
		age := (i128(rules.now_s) - i128(f.updated_s)) * NANOS_PER_SECOND
		candidates[i] = {
			name       = f.root,
			order_ns   = i128(f.updated_s) * NANOS_PER_SECOND,
			age_ns     = age,
			bytes      = f.bytes,
			protection = f.protection,
			index      = i,
		}
	}
	totals := plan(candidates, rules.limits, work_limit) or_return
	for c in candidates {
		if c.selected {families[c.index].selected = true}
	}
	published = true
	return {order = order, families = families, totals = totals, allocator = allocator, storage = storage}, true
}

family_plan_destroy :: proc(p: ^Family_Plan) {
	delete(p.order, p.allocator)
	delete(p.storage, p.allocator)
	p^ = {}
}

Family_Request :: struct {
	mode:           Mode,
	locked:         bool, // every member lock and the store owner are held
	planned, fresh: []Session, // both in id order
	links:          []Link, // read together with `fresh`
	rules:          Family_Rules,
	remaining:      u64, // bytes of the category that are still stored
}

@(private)
same_session :: proc(a, b: Session) -> bool {
	return a.id == b.id && a.root == b.root && a.parent == b.parent && a.workflow == b.workflow &&
		a.status == b.status && a.consistent == b.consistent && a.has_time == b.has_time &&
		a.updated_s == b.updated_s && a.result_bytes == b.result_bytes &&
		a.message_bytes == b.message_bytes && a.hazards == b.hazards && a.orphan == b.orphan
}

// Decide the deletion of one family immediately before it would be applied.
// `allocator` holds only scratch data.
admit_family :: proc(r: Family_Request, allocator := context.allocator) -> Verdict {
	if r.mode != .Apply {return .Preview}
	if !r.locked {return .Execution_Locked}
	when !RECHECK_MUTANT {
		if len(r.planned) != len(r.fresh) {return .Changed_During_Admission}
		for s, i in r.planned {
			if !same_session(s, r.fresh[i]) {return .Changed_During_Admission}
		}
		checked, ok := family_plan(r.fresh, r.links, r.rules, 1, allocator)
		if !ok {return .Changed_During_Admission}
		defer family_plan_destroy(&checked)
		if len(checked.families) != 1 {return .Changed_During_Admission}
		f := checked.families[0]
		if f.protection != .None || f.count != len(r.fresh) {return .Changed_During_Admission}
		age := (i128(r.rules.now_s) - i128(f.updated_s)) * NANOS_PER_SECOND
		if state_of(r.rules.limits) != .Active {return .Changed_During_Admission}
		if !age_reached(r.rules.limits, age) && !cap_exceeded(r.rules.limits, r.remaining) {
			return .Changed_During_Admission
		}
		if r.rules.kind == .Messages && f.bytes == 0 {return .Changed_During_Admission}
	}
	return .Committed
}
