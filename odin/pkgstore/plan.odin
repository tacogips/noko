package pkgstore

import "core:mem"

// One package and the packages it names. All strings are borrowed.
Node :: struct {
	name:         string,
	dependencies: []string,
}

@(private)
Mark :: enum u8 {
	Unseen,
	Open,
	Done,
}

@(private)
node_index :: proc(nodes: []Node, name: string) -> int {
	for n, i in nodes {
		if n.name == name {return i}
	}
	return -1
}

@(private)
visit :: proc(nodes: []Node, at: int, marks: []Mark, order: []string, used: ^int) -> Reason {
	switch marks[at] {
	case .Done: return .None
	case .Open: return .Dependency_Cycle
	case .Unseen:
	}
	marks[at] = .Open
	for dependency in nodes[at].dependencies {
		next := node_index(nodes, dependency)
		if next < 0 {return .Missing_Dependency}
		if reason := visit(nodes, next, marks, order, used); reason != .None {return reason}
	}
	order[used^] = nodes[at].name
	used^ += 1
	marks[at] = .Done
	return .None
}

// The closure of root with every dependency before its dependents. The result
// is owned by allocator and is empty on refusal.
dependency_order :: proc(nodes: []Node, root: string, allocator := context.allocator) -> (order: []string, reason: Reason) {
	start := node_index(nodes, root)
	if start < 0 {return nil, .Missing_Dependency}
	marks, failed := make([]Mark, len(nodes), allocator)
	if failed != mem.Allocator_Error.None {return nil, .Missing_Dependency}
	defer delete(marks, allocator)
	scratch, scratch_err := make([]string, len(nodes), allocator)
	if scratch_err != nil {return nil, .Missing_Dependency}
	defer delete(scratch, allocator)
	used := 0
	reason = visit(nodes, start, marks, scratch, &used)
	if reason != .None {return nil, reason}
	out, out_err := make([]string, used, allocator)
	if out_err != nil {return nil, .Missing_Dependency}
	copy(out, scratch[:used])
	return out, .None
}

// True when another package names this one.
has_dependents :: proc(nodes: []Node, name: string) -> bool {
	for node in nodes {
		if node.name == name {continue}
		for dependency in node.dependencies {
			if dependency == name {return true}
		}
	}
	return false
}

// One admitted workflow row of a store. All strings are borrowed.
Row :: struct {
	package_name, package_version, workflow_id, path, digest: string,
	active:                                                   bool,
}

Delta :: struct {
	inserted, updated, unchanged, pruned: int,
}

// Rows are unique by package name and workflow ID on both sides.
reconcile :: proc(existing, desired: []Row) -> (d: Delta) {
	for want in desired {
		found := false
		for have in existing {
			if have.package_name != want.package_name || have.workflow_id != want.workflow_id {continue}
			found = true
			if have == want {
				d.unchanged += 1
			} else {
				d.updated += 1
			}
			break
		}
		if !found {d.inserted += 1}
	}
	d.pruned = len(existing) - d.unchanged - d.updated
	return
}

rows_match :: proc "contextless" (d: Delta) -> bool {
	return d.inserted == 0 && d.updated == 0 && d.pruned == 0
}

// The only workflow, or else the one named like its package.
select_workflow :: proc(ids: []string, package_name: string) -> (int, bool) {
	if len(ids) == 1 {return 0, true}
	for id, i in ids {
		if id == package_name {return i, true}
	}
	return 0, false
}
