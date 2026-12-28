// Pure decisions for an already authorized subject.
package topicmemory

import "core:strings"
import mr "../memoryrecords"

Action :: enum u8 {Unknown, Show, History, Diff, Export, Edit, Undo, Redo}
Origin :: enum u8 {Unknown, User, Correction, Review}

Change :: struct {
	action: Action,
	origin: Origin,
	policy, principal, request: u64,
	old, next: mr.Head,
	// For an edit only. Movements refer to existing immutable versions.
	document: string,
}

Version :: struct {
	parent: i64,
	document: string,
}

History :: struct {
	head: mr.Head,
	versions: [dynamic]Version,
	changes: [dynamic]Change,
}

snapshot :: proc(h: ^History, version: i64) -> string {
	return EMPTY if version == 0 else h.versions[int(version)-1].document
}

is_write :: proc(action: Action) -> bool {
	return action == .Edit || action == .Undo || action == .Redo
}

@(private)
instructions :: proc(document: string) -> string {
	return document[:strings.index(document, "\n## Preferences\n")]
}

// Both counters are required even when a move returns to a previously
// selected version. Callers check authority before consulting receipts.
@(private)
decide :: proc(h: ^History, change: Change) -> (mr.Head, Failure) {
	if !is_write(change.action) || change.origin < .User || change.origin > .Review ||
	   change.request == 0 || change.policy == 0 || change.principal == 0 {return {}, .Denied}
	if change.old != h.head {return {}, .Stale}
	move: mr.Move
	#partial switch change.action {
	case .Edit:
		if h.head == {} {
			move = mr.Move{status = .Accept, head = {1, 1, 1}}
		} else {
			move = mr.decide_restore(h.head, change.old.current)
		}
	case .Undo:
		if h.head.current == 0 {return {}, .Missing}
		move = mr.decide_undo(h.head, change.old.current, h.versions[int(h.head.current)-1].parent)
	case .Redo:
		if h.head.current == 0 {return {}, .Missing}
		best: i64
		for version, i in h.versions {best = mr.redo_pick(best, i64(i)+1, version.parent, h.head.current)}
		move = mr.decide_redo(h.head, change.old.current, best)
	case: return {}, .Denied
	}
	switch move.status {
	case .Accept:
	case .Missing: return {}, .Missing
	case .Conflict: return {}, .Stale
	case .Exhausted: return {}, .Limit
	case .Corrupt: return {}, .Corrupt
	}
	if change.origin == .Review {
		after := change.document if change.action == .Edit else snapshot(h, move.head.current)
		if instructions(snapshot(h, h.head.current)) != instructions(after) {return {}, .Denied}
	}
	return move.head, .None
}

@(private)
remember :: proc(h: ^History, c: Change) -> Failure {
	if reserve(&h.changes, len(h.changes)+1) != nil {return .Allocation}
	if c.action == .Edit {
		if reserve(&h.versions, len(h.versions)+1) != nil {return .Allocation}
		append_elem(&h.versions, Version{c.old.current, c.document})
	}
	append_elem(&h.changes, c)
	h.head = c.next
	return .None
}
