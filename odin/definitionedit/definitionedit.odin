// Package definitionedit holds the pure history cursor decision of local
// definition edits. It owns no memory, storage or transport.
//
// A branch lists content snapshot sequences. index selects the current content.
// revision is the live head sequence. Every accepted action appends one head.
package definitionedit

// History entries of one branch. Equal to the catalog global history bound.
MAX_ENTRIES :: 65536
// The revision must stay representable as a GraphQL Int.
MAX_REVISION :: i64(max(i32))

Action :: enum u8 {
	Update,
	Undo,
	Redo,
}

Status :: enum u8 {
	Applied,
	Stale, // the caller fences do not name the current version and revision
	Empty, // no adjacent entry in the requested direction
	Full, // the revision or branch limit is reached
	Invalid, // the state itself is not a legal branch
}

// version is the sequence of the content at the cursor.
Fence :: struct {
	version, revision: i64,
}

// On Applied the fields describe the next state. Otherwise they repeat the
// current state, so a refused decision changes nothing.
Decision :: struct {
	status:       Status,
	index, count: int,
	version:      i64,
	revision:     i64,
}

// Built only by the gate to prove that replay detects each defect.
@(private)
MUTANT :: #config(DEFINITION_MUTANT, "")

decide :: proc "contextless" (branch: []i64, index: int, revision: i64, action: Action, expected: Fence) -> Decision {
	count := len(branch)
	if count < 1 || count > MAX_ENTRIES || index < 0 || index >= count || revision < 1 {
		return {status = .Invalid}
	}
	current := Decision{status = .Applied, index = index, count = count, version = branch[index], revision = revision}
	stale := expected.version != branch[index]
	when MUTANT != "missing_revision_check" {
		stale = stale || expected.revision != revision
	}
	if stale {
		current.status = .Stale
		return current
	}
	next := current
	switch action {
	case .Update:
		if index + 1 >= MAX_ENTRIES {
			current.status = .Full
			return current
		}
		next.index = index + 1
		next.count = index + 2
		when MUTANT == "retained_redo" {
			next.count = max(count, index + 2)
		}
	case .Undo:
		if index == 0 {
			current.status = .Empty
			return current
		}
		next.index = index - 1
		when MUTANT == "off_by_one" {
			next.index = index
		}
	case .Redo:
		if index + 1 >= count {
			current.status = .Empty
			return current
		}
		next.index = index + 1
	}
	if revision >= MAX_REVISION {
		current.status = .Full
		return current
	}
	next.revision = revision + 1
	// An update stores new content at the fresh head.
	next.version = next.revision if action == .Update else branch[next.index]
	return next
}
