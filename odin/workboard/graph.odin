package workboard

// Traversals are iterative, mark every task once and scan every location edge
// at most once per walk, so corrupt or cyclic histories stay bounded by the
// table size.

Frame :: struct {
	node: i32,
	next: i32,
}

// True when every location is structurally valid: parent exists in the same
// topic, no topic anchor is placed, one primary per placed task, and the
// graph over ALL primary and secondary edges is acyclic.
graph_ok :: proc(s: ^State) -> (ok: bool, reason: Reason) {
	n := len(s.tasks)
	for &t in s.tasks {
		if t.kind == .Topic && t.count != 0 {return false, .None}
		if t.count == 0 {continue}
		if t.count > MAX_LOCATIONS {return false, .None}
		primaries := 0
		for i in 0 ..< int(t.count) {
			l := t.locations[i]
			if l.primary {primaries += 1}
			if l.parent == t.id {return false, .None}
			p := find_task(s, l.parent)
			if p < 0 || s.tasks[p].topic != t.topic {return false, .None}
			for j in 0 ..< i {
				if t.locations[j].parent == l.parent {return false, .None}
			}
		}
		if primaries != 1 {return false, .None}
	}
	color, cok := scratch_ints(s, n)
	stack, sok := scratch_ints(s, 2 * n + 2)
	defer delete(color, s.allocator)
	defer delete(stack, s.allocator)
	if !cok || !sok {return false, .Out_Of_Memory}
	for root in 0 ..< n {
		if color[root] != 0 {continue}
		sp := 0
		stack[0], stack[1] = i32(root), 0
		sp = 1
		color[root] = 1
		for sp > 0 {
			node := int(stack[2 * (sp - 1)])
			loc := int(stack[2 * (sp - 1) + 1])
			task := &s.tasks[node]
			if loc < int(task.count) {
				stack[2 * (sp - 1) + 1] += 1
				p := find_task(s, task.locations[loc].parent)
				if p < 0 {continue}
				when MUTANT == "secondary_cycle" {
					if !task.locations[loc].primary {continue}
				}
				switch color[p] {
				case 1: return false, .None
				case 0:
					color[p] = 1
					stack[2 * sp], stack[2 * sp + 1] = i32(p), 0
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

// Is `target` reachable from `start` by walking up through every location?
// Used to reject a parent that is a descendant of the moved item.
reaches_up :: proc(s: ^State, start: int, target: Task_ID) -> (found: bool, reason: Reason) {
	n := len(s.tasks)
	seen, sok := scratch_ints(s, n)
	stack, kok := scratch_ints(s, n + 1)
	defer delete(seen, s.allocator)
	defer delete(stack, s.allocator)
	if !sok || !kok {return false, .Out_Of_Memory}
	sp := 1
	stack[0] = i32(start)
	seen[start] = 1
	for sp > 0 {
		sp -= 1
		node := int(stack[sp])
		if s.tasks[node].id == target {return true, .None}
		t := &s.tasks[node]
		for i in 0 ..< int(t.count) {
			when MUTANT == "secondary_cycle" {
				if !t.locations[i].primary {continue}
			}
			p := find_task(s, t.locations[i].parent)
			if p >= 0 && seen[p] == 0 {
				seen[p] = 1
				stack[sp] = i32(p)
				sp += 1
			}
		}
	}
	return false, .None
}

// Parent legality shared by create, move and locate.
check_parent :: proc(s: ^State, idx: int, parent: Task_ID) -> Reason {
	if parent == 0 || parent == s.tasks[idx].id {return .Invalid_Parent}
	p := find_task(s, parent)
	if p < 0 || s.tasks[p].topic != s.tasks[idx].topic {return .Invalid_Parent}
	found, why := reaches_up(s, p, s.tasks[idx].id)
	if why != .None {return why}
	if found {return .Cycle}
	return .None
}

// Reachability over dependency links from `from` toward `target`.
link_reaches :: proc(s: ^State, from, target: Task_ID) -> (found: bool, reason: Reason) {
	n := len(s.tasks)
	seen, sok := scratch_ints(s, n)
	stack, kok := scratch_ints(s, n + 1)
	defer delete(seen, s.allocator)
	defer delete(stack, s.allocator)
	if !sok || !kok {return false, .Out_Of_Memory}
	start := find_task(s, from)
	if start < 0 {return false, .None}
	sp := 1
	stack[0] = i32(start)
	seen[start] = 1
	for sp > 0 {
		sp -= 1
		node := int(stack[sp])
		if s.tasks[node].id == target {return true, .None}
		for l in s.links {
			if l.from != s.tasks[node].id {continue}
			q := find_task(s, l.to)
			if q >= 0 && seen[q] == 0 {
				seen[q] = 1
				stack[sp] = i32(q)
				sp += 1
			}
		}
	}
	return false, .None
}

// Flags for every task. Cycles are found over primary edges so display can
// break them. Never mutates state.
analyze :: proc(s: ^State, out: []Anomalies) -> ([]i32, Reason) {
	n := len(s.tasks)
	parent_of, pok := scratch_ints(s, n)
	color, cok := scratch_ints(s, n)
	path, kok := scratch_ints(s, n)
	defer delete(color, s.allocator)
	defer delete(path, s.allocator)
	if !pok || !cok || !kok {
		delete(parent_of, s.allocator)
		return nil, .Out_Of_Memory
	}
	for &t, i in s.tasks {
		parent_of[i] = -1
		out[i] = {}
		for j in 0 ..< int(t.count) {
			l := t.locations[j]
			p := find_task(s, l.parent)
			if p < 0 {
				if l.primary {out[i] += {.Missing_Parent}} else {out[i] += {.Dangling_Location}}
			} else if s.tasks[p].topic != t.topic {
				out[i] += {.Foreign_Parent}
			} else if l.primary {
				parent_of[i] = i32(p)
			}
		}
	}
	for root in 0 ..< n {
		if color[root] != 0 {continue}
		len_path := 0
		cur := i32(root)
		for cur >= 0 && color[cur] == 0 {
			color[cur] = 1
			path[len_path] = cur
			len_path += 1
			cur = parent_of[cur]
		}
		if cur >= 0 && color[cur] == 1 {
			at := 0
			for path[at] != cur {at += 1}
			for k in at ..< len_path {out[path[k]] += {.Cycle}}
		}
		for k in 0 ..< len_path {color[path[k]] = 2}
	}
	return parent_of, .None
}
