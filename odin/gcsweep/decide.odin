// Pure decisions of `noko gc`. No storage, argument, environment or provider
// access happens here. Inputs are borrowed for one call.
package gcsweep

import "core:slice"

NANOS_PER_SECOND :: i128(1_000_000_000)
SECONDS_PER_DAY :: i128(86_400)
DAY_NANOS :: SECONDS_PER_DAY * NANOS_PER_SECOND
// A log younger than this is kept even under size pressure.
LOG_GRACE_NANOS :: DAY_NANOS
// Generated entries need every node strictly older than this.
GENERATED_AGE_NANOS :: 30 * DAY_NANOS
LOG_WORK_LIMIT :: 1000
FAMILY_WORK_LIMIT :: 500
// Family byte accounting stays within the signed 64-bit range.
MAX_FAMILY_BYTES :: u64(max(i64))

// Fault control for the replay only. Release builds never define it.
IDENTITY_MUTANT :: #config(GCSWEEP_MUTANT_IDENTITY, false)

// Declared in the bytewise order of the report codes.
Reason :: enum u8 {
	None,
	Changed_During_Admission,
	Concurrency_Lease,
	Execution_Locked,
	External_Runtime_Ownership,
	Hidden,
	Kept_Workflow,
	Nonterminal_Or_Conflicting_Status,
	Not_Regular_File,
	Ownership_Unverified,
	Pending_Handover,
	Pinned,
	Symlink,
	Unknown_Or_Future_Timestamp,
	Unresolved_Lineage,
	Within_Grace_Window,
}

@(rodata)
REASON_CODES := [Reason]string {
	.None                              = "",
	.Changed_During_Admission          = "changedDuringAdmission",
	.Concurrency_Lease                 = "concurrencyLease",
	.Execution_Locked                  = "executionLocked",
	.External_Runtime_Ownership        = "externalRuntimeOwnership",
	.Hidden                            = "hidden",
	.Kept_Workflow                     = "keptWorkflow",
	.Nonterminal_Or_Conflicting_Status = "nonterminalOrConflictingStatus",
	.Not_Regular_File                  = "notRegularFile",
	.Ownership_Unverified              = "ownershipUnverified",
	.Pending_Handover                  = "pendingHandover",
	.Pinned                            = "pinned",
	.Symlink                           = "symlink",
	.Unknown_Or_Future_Timestamp       = "unknownOrFutureTimestamp",
	.Unresolved_Lineage                = "unresolvedLineage",
	.Within_Grace_Window               = "withinGraceWindow",
}

Counts :: [Reason]u64

Limits :: struct {
	keep_forever: bool,
	has_age:      bool,
	age_days:     u32,
	has_bytes:    bool,
	bytes:        u64,
}

State :: enum u8 {
	Not_Configured,
	Keep_Forever,
	Active,
}

state_of :: proc(l: Limits) -> State {
	if l.keep_forever {return .Keep_Forever}
	if l.has_age || l.has_bytes {return .Active}
	return .Not_Configured
}

age_reached :: proc(l: Limits, age_ns: i128) -> bool {
	return l.has_age && age_ns >= i128(l.age_days) * DAY_NANOS
}

cap_exceeded :: proc(l: Limits, remaining: u64) -> bool {
	return l.has_bytes && remaining > l.bytes
}

Candidate :: struct {
	name:       string, // borrowed
	order_ns:   i128,
	age_ns:     i128,
	bytes:      u64,
	protection: Reason,
	selected:   bool,
}

Plan :: struct {
	before, remaining, selected_bytes: u64,
	selected_count:                    int,
	work_limit_reached:                bool,
	protected:                         Counts,
}

@(private)
candidate_less :: proc(a, b: Candidate) -> bool {
	if a.order_ns != b.order_ns {return a.order_ns < b.order_ns}
	return a.name < b.name
}

// Order the candidates and mark the selection. Every candidate counts in
// `before`, protected ones included. Each selection is subtracted once.
plan :: proc(candidates: []Candidate, limits: Limits, work_limit: int) -> (result: Plan, ok: bool) {
	slice.sort_by(candidates, candidate_less)
	for &c in candidates {
		c.selected = false
		if c.bytes > max(u64) - result.before {return {}, false}
		result.before += c.bytes
	}
	result.remaining = result.before
	if state_of(limits) != .Active {
		for c in candidates {
			if c.protection != .None {result.protected[c.protection] += 1}
		}
		return result, true
	}
	for &c in candidates {
		if c.protection != .None {
			result.protected[c.protection] += 1
			continue
		}
		if !age_reached(limits, c.age_ns) && !cap_exceeded(limits, result.remaining) {continue}
		if result.selected_count >= work_limit {
			result.work_limit_reached = true
			continue
		}
		c.selected = true
		result.selected_count += 1
		result.selected_bytes += c.bytes
		result.remaining -= c.bytes
	}
	return result, true
}

Entry_Kind :: enum u8 {
	Regular,
	Link,
	Directory,
	Special,
}

Log_Entry :: struct {
	name:     string, // borrowed
	kind:     Entry_Kind,
	size:     u64,
	mtime_ns: i128,
}

// Log selection. Without verified authority every entry that the age or cap
// rule selects is counted as protected and nothing is selected.
plan_logs :: proc(
	entries: []Log_Entry,
	limits: Limits,
	now_ns: i128,
	verified: bool,
	work_limit: int,
	allocator := context.allocator,
) -> (result: Plan, ok: bool) {
	candidates, err := make([]Candidate, len(entries), allocator)
	if err != nil {return {}, false}
	defer delete(candidates, allocator)
	excluded: Counts
	count := 0
	for e in entries {
		why := Reason.None
		switch e.kind {
		case .Link:
			why = .Symlink
		case .Directory, .Special:
			why = .Not_Regular_File
		case .Regular:
			if len(e.name) > 0 && e.name[0] == '.' {why = .Hidden}
		}
		if why != .None {
			excluded[why] += 1
			continue
		}
		age := now_ns - e.mtime_ns
		candidates[count] = Candidate {
			name       = e.name,
			order_ns   = e.mtime_ns,
			age_ns     = age,
			bytes      = e.size,
			protection = .Within_Grace_Window if age < LOG_GRACE_NANOS else .None,
		}
		count += 1
	}
	result = plan(candidates[:count], limits, work_limit if verified else max(int)) or_return
	for n, reason in excluded {result.protected[reason] += n}
	if !verified {
		result.protected[.Ownership_Unverified] += u64(result.selected_count)
		result.selected_count = 0
		result.selected_bytes = 0
		result.remaining = result.before
		result.work_limit_reached = false
	}
	return result, true
}

// A node of a generated tree is aged only when strictly older than the cutoff.
node_aged :: proc(mtime_ns, now_ns: i128) -> bool {
	return mtime_ns < now_ns - GENERATED_AGE_NANOS
}

Scope :: enum u8 {
	User,
	Project,
	All,
}

Kind :: enum u8 {
	User,
	Project,
}

Mode :: enum u8 {
	Apply,
	Preview,
}

// What a producer would have to prove before anything may be removed. The
// production adapter never builds one, so its authority is always nil.
Verified :: struct {
	store, dev, ino, generation: u64,
	closed, exclusion_held:      bool,
}

Authority :: union {
	Verified,
}

Evidence :: struct {
	limits:                 Limits,
	scope:                  Kind,
	store:                  u64,
	root_dev, root_ino:     u64,
	parent_dev, parent_ino: u64,
	dev, ino:               u64,
	kind:                   Entry_Kind,
	owner, permissions:     u32,
	links, size:            u64,
	mtime_ns, ctime_ns:     i128,
	generation, membership: u64,
	references, pins:       u64,
	active:                 bool,
}

Commit_Request :: struct {
	id:        u64,
	mode:      Mode,
	authority: Authority,
	selected:  bool,
	busy:      bool,
	planned:   Evidence,
	fresh:     Evidence,
	// Current accounting for the recomputed eligibility.
	now_ns:    i128,
	remaining: u64,
	min_age:   i128,
}

Verdict :: enum u8 {
	Committed,
	Preview,
	Unverified_Authority,
	Not_Selected,
	Already_Committed,
	Execution_Locked,
	Changed_During_Admission,
}

@(private)
same_evidence :: proc(planned, fresh: Evidence) -> bool {
	when IDENTITY_MUTANT {
		blind := fresh
		blind.dev, blind.ino = planned.dev, planned.ino
		return planned == blind
	} else {
		return planned == fresh
	}
}

// Decide one removal immediately before it would be applied. `committed` holds
// the identities already admitted by this run. No other candidate is ever
// substituted for a refused one.
commit :: proc(r: Commit_Request, committed: []u64) -> Verdict {
	if r.mode != .Apply {return .Preview}
	proof, verified := r.authority.(Verified)
	if !verified {return .Unverified_Authority}
	if !r.selected {return .Not_Selected}
	for id in committed {
		if id == r.id {return .Already_Committed}
	}
	if r.busy {return .Execution_Locked}
	if !same_evidence(r.planned, r.fresh) {return .Changed_During_Admission}
	f := r.fresh
	if f.active || f.pins != 0 || f.references != 0 {return .Changed_During_Admission}
	bound := proof.store == f.store && proof.generation == f.generation && proof.closed
	when !IDENTITY_MUTANT {
		bound = bound && proof.dev == f.dev && proof.ino == f.ino
	}
	if !bound {return .Changed_During_Admission}
	if !proof.exclusion_held {return .Execution_Locked}
	age := r.now_ns - f.mtime_ns
	if age < r.min_age || state_of(f.limits) != .Active {return .Changed_During_Admission}
	if !age_reached(f.limits, age) && !cap_exceeded(f.limits, r.remaining) {return .Changed_During_Admission}
	return .Committed
}

Status :: enum u8 {
	Completed,
	Failed,
	Cancelled,
	Running,
	Paused,
	Conflicting,
}

Hazard :: enum u8 {
	Kept_Workflow,
	Concurrency_Lease,
	Active_Task,
	Pending_Handover,
	Pinned,
	Live_Reference,
	Busy_Lock,
}

Member :: struct {
	id, parent:                string, // borrowed. A root has an empty parent.
	status:                    Status,
	has_time:                  bool,
	updated_ns:                i128,
	header, payload, artifact: u64,
	hazards:                   bit_set[Hazard],
}

Byte_Kind :: enum u8 {
	Results,
	Messages,
}

@(private)
index_of :: proc(members: []Member, id: string) -> (int, int) {
	found, count := -1, 0
	for m, i in members {
		if m.id == id {
			found = i
			count += 1
		}
	}
	return found, count
}

// The root of one member. `resolved` is false for a missing parent, a cycle or
// a repeated identity. The returned name then still groups the member.
@(private)
root_of :: proc(members: []Member, at: int) -> (root: string, resolved: bool) {
	current := at
	for _ in 0 ..= len(members) {
		m := members[current]
		if _, n := index_of(members, m.id); n != 1 {return m.id, false}
		if m.parent == "" {return m.id, true}
		next, n := index_of(members, m.parent)
		if n != 1 {return m.parent, false}
		current = next
	}
	// A cycle. Name it by its smallest member so the group is stable.
	smallest := members[current].id
	walk := current
	for _ in 0 ..= len(members) {
		walk, _ = index_of(members, members[walk].parent)
		if members[walk].id < smallest {smallest = members[walk].id}
	}
	return smallest, false
}

@(private)
member_bytes :: proc(m: Member, kind: Byte_Kind) -> (u64, bool) {
	first := m.header if kind == .Results else m.artifact
	if first > MAX_FAMILY_BYTES || m.payload > MAX_FAMILY_BYTES - first {return 0, false}
	return first + m.payload, true
}

// The protection of one member in report precedence order.
@(private)
member_reason :: proc(m: Member, resolved: bool, now_ns: i128) -> Reason {
	if .Kept_Workflow in m.hazards {return .Kept_Workflow}
	if !resolved {return .Unresolved_Lineage}
	if m.status == .Running || m.status == .Paused || m.status == .Conflicting {
		return .Nonterminal_Or_Conflicting_Status
	}
	if !m.has_time || m.updated_ns > now_ns {return .Unknown_Or_Future_Timestamp}
	if .Concurrency_Lease in m.hazards {return .Concurrency_Lease}
	if .Active_Task in m.hazards {return .External_Runtime_Ownership}
	if .Pending_Handover in m.hazards {return .Pending_Handover}
	if .Pinned in m.hazards || .Live_Reference in m.hazards {return .Pinned}
	if .Busy_Lock in m.hazards {return .Execution_Locked}
	return .None
}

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

// Group sessions into whole families. One hazard protects the whole family.
// Zero byte message families are skipped. The caller owns the result.
family_candidates :: proc(
	members: []Member,
	kind: Byte_Kind,
	now_ns: i128,
	allocator := context.allocator,
) -> (result: [dynamic]Candidate, ok: bool) {
	result.allocator = allocator
	defer if !ok {
		delete(result)
		result = {}
	}
	for m, at in members {
		root, resolved := root_of(members, at)
		bytes := member_bytes(m, kind) or_return
		reason := member_reason(m, resolved, now_ns)
		updated := m.updated_ns if m.has_time else now_ns
		found := -1
		for c, i in result {
			if c.name == root {found = i}
		}
		if found < 0 {
			_, err := append(&result, Candidate{root, updated, now_ns - updated, bytes, reason, false})
			if err != nil {return}
			continue
		}
		c := &result[found]
		if bytes > MAX_FAMILY_BYTES - c.bytes {return}
		c.bytes += bytes
		c.order_ns = max(c.order_ns, updated)
		c.age_ns = now_ns - c.order_ns
		if REASON_RANK[reason] < REASON_RANK[c.protection] {c.protection = reason}
	}
	if kind == .Messages {
		kept := 0
		for c in result {
			if c.bytes == 0 {continue}
			result[kept] = c
			kept += 1
		}
		resize(&result, kept)
	}
	return result, true
}
