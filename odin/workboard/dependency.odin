package workboard

import "core:slice"

// Prerequisites and bounded hierarchy reads. A dependency is an explicit
// directed edge from a dependent Task to a required Task. It is independent of
// generic links and of placement. All walks are iterative, mark each task once
// and allocate only scratch that is released on every exit.

// First table index whose dependent is at least `id`.
@(private)
dep_lower :: proc(s: ^State, id: Task_ID) -> int {
	lo, hi := 0, len(s.deps)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if s.deps[mid].task < id {lo = mid + 1} else {hi = mid}
	}
	return lo
}

@(private)
dep_index :: proc(s: ^State, task, required: Task_ID) -> int {
	for i := dep_lower(s, task); i < len(s.deps) && s.deps[i].task == task; i += 1 {
		if s.deps[i].required == required {return i}
	}
	return -1
}

// Structural check of the prerequisite table: bounded, strictly sorted, both
// ends are Tasks of one topic, no self edge and no cycle. Corrupt input is
// reported rather than interpreted as ready.
deps_ok :: proc(s: ^State) -> (ok: bool, reason: Reason) {
	if len(s.deps) > MAX_DEPS {return false, .None}
	for d, i in s.deps {
		if d.task == d.required {return false, .None}
		if i > 0 {
			p := s.deps[i - 1]
			if p.task > d.task || (p.task == d.task && p.required >= d.required) {return false, .None}
		}
		a, b := find_task(s, d.task), find_task(s, d.required)
		if a < 0 || b < 0 {return false, .None}
		if s.tasks[a].kind != .Task || s.tasks[b].kind != .Task || s.tasks[a].topic != s.tasks[b].topic {return false, .None}
	}
	if len(s.deps) == 0 {return true, .None}
	n := len(s.tasks)
	color, cok := scratch_ints(s, n)
	stack, sok := scratch_ints(s, 2 * n + 2)
	defer delete(color, s.allocator)
	defer delete(stack, s.allocator)
	if !cok || !sok {return false, .Out_Of_Memory}
	for root in 0 ..< n {
		if color[root] != 0 {continue}
		color[root] = 1
		stack[0], stack[1] = i32(root), i32(dep_lower(s, s.tasks[root].id))
		sp := 1
		for sp > 0 {
			node := int(stack[2 * (sp - 1)])
			at := int(stack[2 * (sp - 1) + 1])
			if at < len(s.deps) && s.deps[at].task == s.tasks[node].id {
				stack[2 * (sp - 1) + 1] += 1
				p := find_task(s, s.deps[at].required)
				switch color[p] {
				case 1: return false, .None
				case 0:
					color[p] = 1
					stack[2 * sp], stack[2 * sp + 1] = i32(p), i32(dep_lower(s, s.tasks[p].id))
					sp += 1
				}
			} else {
				color[node] = 2
				sp -= 1
			}
		}
	}
	return true, .None
}

// Does `from` reach `target` through prerequisites?
@(private)
dep_reaches :: proc(s: ^State, from, target: Task_ID) -> (found: bool, reason: Reason) {
	n := len(s.tasks)
	seen, sok := scratch_ints(s, n)
	stack, kok := scratch_ints(s, n + 1)
	defer delete(seen, s.allocator)
	defer delete(stack, s.allocator)
	if !sok || !kok {return false, .Out_Of_Memory}
	start := find_task(s, from)
	if start < 0 {return false, .None}
	seen[start] = 1
	stack[0] = i32(start)
	sp := 1
	for sp > 0 {
		sp -= 1
		id := s.tasks[stack[sp]].id
		if id == target {return true, .None}
		for i := dep_lower(s, id); i < len(s.deps) && s.deps[i].task == id; i += 1 {
			q := find_task(s, s.deps[i].required)
			if q >= 0 && seen[q] == 0 {
				seen[q] = 1
				stack[sp] = i32(q)
				sp += 1
			}
		}
	}
	return false, .None
}

// Every distinct prerequisite reachable from `id` by one or more explicit
// edges whose status is not Done, ascending. Done nodes are traversed.
// Cancelled still blocks. The caller allocator owns the result.
blockers :: proc(s: ^State, id: Task_ID, allocator: mem_allocator) -> (out: []Task_ID, reason: Reason) {
	start := find_task(s, id)
	if start < 0 {return nil, .Missing_Task}
	n := len(s.tasks)
	seen, e1 := make([]bool, n, allocator)
	stack, e2 := make([]i32, n + 1, allocator)
	list_, e3 := make([dynamic]Task_ID, 0, 8, allocator)
	if e1 != .None || e2 != .None || e3 != .None {
		delete(seen, allocator)
		delete(stack, allocator)
		delete(list_)
		return nil, .Out_Of_Memory
	}
	defer delete(seen, allocator)
	defer delete(stack, allocator)
	seen[start] = true
	stack[0] = i32(start)
	sp := 1
	for sp > 0 {
		sp -= 1
		nid := s.tasks[stack[sp]].id
		for i := dep_lower(s, nid); i < len(s.deps) && s.deps[i].task == nid; i += 1 {
			if !blockers_visit(s, find_task(s, s.deps[i].required), seen, stack, &sp, &list_) {
				delete(list_)
				return nil, .Out_Of_Memory
			}
		}
		when MUTANT == "generic_as_blocker" {
			for l in s.links {
				if l.from == nid && !blockers_visit(s, find_task(s, l.to), seen, stack, &sp, &list_) {
					delete(list_)
					return nil, .Out_Of_Memory
				}
			}
		}
	}
	slice.sort(list_[:])
	return list_[:], .None
}

// Mark one prerequisite, record it when it is not Done and queue it for the
// walk. False means the result list could not grow.
@(private)
blockers_visit :: proc(board: ^State, at: int, marked: []bool, queue: []i32, top: ^int, found: ^[dynamic]Task_ID) -> bool {
	if at < 0 || marked[at] {return true}
	marked[at] = true
	if board.tasks[at].status != .Done {
		if _, err := append(found, board.tasks[at].id); err != .None {return false}
	}
	when MUTANT != "direct_only" {
		queue[top^] = i32(at)
		top^ += 1
	}
	return true
}

// The one readiness predicate. None means every transitive prerequisite is
// Done. Malformed input or a failed allocation is never ready.
dependency_gate :: proc(s: ^State, id: Task_ID) -> Reason {
	b, why := blockers(s, id, s.allocator)
	if why != .None {return why}
	defer delete(b, s.allocator)
	return len(b) > 0 ? .Unsatisfied_Dependency : .None
}

// ---- commands --------------------------------------------------------------

@(private)
do_unlink :: proc(s: ^State, c: Remove_Link, r: ^Result) {
	if !topic_valid(c.topic) {r.reason = .Invalid_Topic;return}
	if !topic_registered(s, c.topic) {r.reason = .Missing_Topic;return}
	a, b := find_task(s, c.from), find_task(s, c.to)
	if a < 0 || b < 0 {r.reason = .Missing_Task;return}
	if s.tasks[a].topic != c.topic || s.tasks[b].topic != c.topic {r.reason = .Scope_Mismatch;return}
	for l, i in s.links {
		if l.from == c.from && l.to == c.to {
			ordered_remove(&s.links, i)
			r.link = l.id
			r.changed = true
			return
		}
	}
	r.reason = .Not_Linked
}

@(private)
dep_endpoints :: proc(s: ^State, topic: Topic_ID, task, required: Task_ID) -> (a, b: int, why: Reason) {
	if !topic_valid(topic) {return 0, 0, .Invalid_Topic}
	if !topic_registered(s, topic) {return 0, 0, .Missing_Topic}
	a, b = find_task(s, task), find_task(s, required)
	if a < 0 || b < 0 {return 0, 0, .Missing_Task}
	if s.tasks[a].topic != topic || s.tasks[b].topic != topic {return 0, 0, .Scope_Mismatch}
	return a, b, .None
}

@(private)
do_depend :: proc(s: ^State, c: Add_Dependency, r: ^Result) {
	a, b, why := dep_endpoints(s, c.topic, c.task, c.required)
	if why != .None {r.reason = why;return}
	if c.task == c.required {r.reason = .Self_Dependency;return}
	if s.tasks[a].kind != .Task || s.tasks[b].kind != .Task {r.reason = .Invalid_Kind;return}
	if dep_index(s, c.task, c.required) >= 0 {r.reason = .Duplicate_Dependency;return}
	if len(s.deps) >= MAX_DEPS {r.reason = .Table_Full;return}
	found, cwhy := dep_reaches(s, c.required, c.task)
	if cwhy != .None {r.reason = cwhy;return}
	if found {r.reason = .Dependency_Cycle;return}
	if err := reserve(&s.deps, len(s.deps) + 1); err != .None {r.reason = .Out_Of_Memory;return}
	at := dep_lower(s, c.task)
	for at < len(s.deps) && s.deps[at].task == c.task && s.deps[at].required < c.required {at += 1}
	if _, err := inject_at(&s.deps, at, Dependency{c.task, c.required}); err != .None {r.reason = .Out_Of_Memory;return}
	r.changed = true
}

@(private)
do_undepend :: proc(s: ^State, c: Remove_Dependency, r: ^Result) {
	_, _, why := dep_endpoints(s, c.topic, c.task, c.required)
	if why != .None {r.reason = why;return}
	at := dep_index(s, c.task, c.required)
	if at < 0 {r.reason = .Not_Dependent;return}
	when MUTANT == "wrong_removal" {
		at = dep_lower(s, c.task)
	}
	ordered_remove(&s.deps, at)
	r.changed = true
}

@(private)
do_unblock :: proc(s: ^State, c: Unblock, r: ^Result) {
	idx := find_task(s, c.id)
	if idx < 0 {r.reason = .Missing_Task;return}
	if s.tasks[idx].revision != c.expected_revision {r.reason = .Stale_Revision;return}
	if s.tasks[idx].status != .Blocked {r.reason = .Illegal_Transition;return}
	do_status(s, Set_Status{c.id, .Todo, c.expected_revision}, r)
}

// ---- bounded reads ---------------------------------------------------------

Tree_Edge :: struct {
	parent:   Task_ID,
	child:    Task_ID,
	position: u64,
	primary:  bool,
}

// nodes are in breadth first order, each once at its minimum distance (Row
// depth). edges list every traversed parent-child placement.
Tree :: struct {
	allocator: mem_allocator,
	version:   u64,
	root:      Task_ID,
	depth:     int,
	truncated: bool,
	nodes:     []Row,
	edges:     []Tree_Edge,
}

tree_release :: proc(t: ^Tree) {
	delete(t.nodes, t.allocator)
	delete(t.edges, t.allocator)
	t^ = {}
}

Dependencies :: struct {
	allocator: mem_allocator,
	version:   u64,
	task:      Task_ID,
	direct:    []Task_ID,
	blockers:  []Task_ID,
	ready:     bool,
}

dependencies_release :: proc(d: ^Dependencies) {
	delete(d.direct, d.allocator)
	delete(d.blockers, d.allocator)
	d^ = {}
}

// Strict full-graph validation: placement and prerequisites, even outside the
// requested walk. No partial view follows a failure.
@(private)
strict_ok :: proc(s: ^State, allocator: mem_allocator) -> Reason {
	ctx := s^
	ctx.allocator = allocator
	if ok, why := graph_ok(&ctx); !ok {return why != .None ? why : .Corrupt_Graph}
	return .None
}

@(private)
tree_fail :: proc(partial_nodes: ^[dynamic]Row, partial_edges: ^[dynamic]Tree_Edge) -> (Tree, Reason) {
	delete(partial_nodes^)
	delete(partial_edges^)
	return {}, .Out_Of_Memory
}

// Breadth first placement walk below `root` to `max_depth` levels.
tree :: proc(s: ^State, root: Task_ID, max_depth: int, allocator := context.allocator) -> (out: Tree, reason: Reason) {
	ri := find_task(s, root)
	if ri < 0 {return {}, .Missing_Task}
	if max_depth < 0 || max_depth >= MAX_ROWS {return {}, .Invalid}
	if why := strict_ok(s, allocator); why != .None {return {}, why}
	context.allocator = allocator
	n := len(s.tasks)
	dist, derr := make([]int, n, allocator)
	nodes, nerr := make([dynamic]Row, 0, 16, allocator)
	edges, eerr := make([dynamic]Tree_Edge, 0, 16, allocator)
	queue, qerr := make([]int, n, allocator)
	if derr != .None || nerr != .None || eerr != .None || qerr != .None {
		delete(dist, allocator)
		delete(nodes)
		delete(edges)
		delete(queue, allocator)
		return {}, .Out_Of_Memory
	}
	defer delete(dist, allocator)
	defer delete(queue, allocator)
	for i in 0 ..< n {dist[i] = -1}
	truncated := false
	head, tail := 0, 1
	queue[0] = ri
	dist[ri] = 0
	for head < tail {
		idx := queue[head]
		head += 1
		t := &s.tasks[idx]
		pos: u64
		if p := primary_index(t); p >= 0 {pos = t.locations[p].position}
		if _, err := append(&nodes, make_row(t, {}, dist[idx], pos)); err != .None {return tree_fail(&nodes, &edges)}
		kids, ok := children_of(s, t.id, allocator)
		if !ok {return tree_fail(&nodes, &edges)}
		if dist[idx] >= max_depth {
			if len(kids) > 0 {truncated = true}
			delete(kids, allocator)
			continue
		}
		for k in kids {
			ct := &s.tasks[k.idx]
			at := location_index(ct, t.id)
			primary := ct.locations[at].primary
			when MUTANT == "primary_only" {
				if !primary {continue}
			}
			if _, err := append(&edges, Tree_Edge{t.id, ct.id, k.pos, primary}); err != .None {
				delete(kids, allocator)
				return tree_fail(&nodes, &edges)
			}
			if dist[k.idx] < 0 {
				dist[k.idx] = dist[idx] + 1
				queue[tail] = k.idx
				tail += 1
			}
		}
		delete(kids, allocator)
	}
	return Tree{allocator = allocator, version = s.version, root = root, depth = max_depth, truncated = truncated, nodes = nodes[:], edges = edges[:]}, .None
}

// Direct prerequisites, transitive blockers and readiness of one task.
dependencies :: proc(s: ^State, id: Task_ID, allocator := context.allocator) -> (out: Dependencies, reason: Reason) {
	idx := find_task(s, id)
	if idx < 0 {return {}, .Missing_Task}
	if why := strict_ok(s, allocator); why != .None {return {}, why}
	ctx := s^
	ctx.allocator = allocator
	b, why := blockers(&ctx, id, allocator)
	if why != .None {return {}, why}
	lo := dep_lower(s, id)
	hi := lo
	for hi < len(s.deps) && s.deps[hi].task == id {hi += 1}
	direct, derr := make([]Task_ID, hi - lo, allocator)
	if derr != .None {
		delete(b, allocator)
		return {}, .Out_Of_Memory
	}
	for i in lo ..< hi {direct[i - lo] = s.deps[i].required}
	return Dependencies{allocator = allocator, version = s.version, task = id, direct = direct, blockers = b, ready = len(b) == 0}, .None
}
