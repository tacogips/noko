// Package definitionretention holds the pure decision of local definition
// history cleanup. It performs no storage, transport or authorization work.
//
// A branch lists the content snapshot sequences of one live definition in
// ascending order, including the redo suffix. index selects the current
// content and revision is the live head sequence. Cleanup only removes branch
// membership. It never describes erasing content.
//
// An entry is kept when it is the branch base, the cursor, an explicit pin or
// one of the last keep entries. Recent entries are counted before the other
// protections are added.
package definitionretention

import "core:mem"

// History entries of one branch. Equal to the catalog global history bound.
MAX_ENTRIES :: 65536
// The revision must stay representable as a GraphQL Int.
MAX_REVISION :: i64(max(i32))

Status :: enum u8 {
	Applied, // at least one entry leaves the branch
	Unchanged, // nothing is eligible
	Stale, // the caller fences do not name the current version and revision
	Full, // the revision limit is reached
	Invalid, // the state is not a legal branch
	Out_Of_Memory,
}

// version is the sequence of the content at the cursor.
Fence :: struct {
	version, revision: i64,
}

// survivors and removed keep branch order and share one allocation owned by
// this value. They are empty on every refusal. index, version and revision
// describe the next state on Applied and repeat the current one otherwise.
Decision :: struct {
	status:             Status,
	survivors, removed: []i64,
	index:              int,
	version, revision:  i64,
	storage:            []i64,
	allocator:          mem.Allocator,
}

// Built only by the gate to prove that replay detects a lost protection.
@(private)
MUTANT :: #config(DEFINITION_RETENTION_MUTANT, "")

@(private)
is_protected :: proc "contextless" (branch: []i64, position, index: int, pins: []i64, keep: int) -> bool {
	if position == 0 || position >= len(branch) - keep {
		return true
	}
	when MUTANT != "unprotected_cursor" {
		if position == index {
			return true
		}
	}
	for pin in pins {
		if pin == branch[position] {
			return true
		}
	}
	return false
}

// Positive, strictly ascending and never newer than the head. Every pin must
// name a branch entry.
@(private)
valid_branch :: proc "contextless" (branch: []i64, index: int, revision: i64, pins: []i64) -> bool {
	if len(branch) < 1 || len(branch) > MAX_ENTRIES || index < 0 || index >= len(branch) || revision < 1 {
		return false
	}
	previous: i64
	for sequence in branch {
		if sequence <= previous || sequence > revision {
			return false
		}
		previous = sequence
	}
	for pin in pins {
		found := false
		for sequence in branch {
			found = found || sequence == pin
		}
		if !found {
			return false
		}
	}
	return true
}

// Inputs are borrowed for the call. Release the result with release.
decide :: proc(branch: []i64, index: int, revision: i64, expected: Fence, pins: []i64, keep: int, allocator: mem.Allocator) -> Decision {
	if keep < 0 || !valid_branch(branch, index, revision, pins) {
		return {status = .Invalid}
	}
	current := Decision{status = .Unchanged, index = index, version = branch[index], revision = revision}
	if expected.version != branch[index] || expected.revision != revision {
		current.status = .Stale
		return current
	}
	dropped := 0
	for _, position in branch {
		if !is_protected(branch, position, index, pins, keep) {
			dropped += 1
		}
	}
	if dropped > 0 && revision >= MAX_REVISION {
		current.status = .Full
		return current
	}
	storage, allocation_error := make([]i64, len(branch), allocator)
	if allocation_error != nil {
		current.status = .Out_Of_Memory
		return current
	}
	kept := len(branch) - dropped
	survivor, gone, before := 0, kept, 0
	for sequence, position in branch {
		if is_protected(branch, position, index, pins, keep) {
			if position < index {
				before += 1
			}
			storage[survivor] = sequence
			survivor += 1
		} else {
			storage[gone] = sequence
			gone += 1
		}
	}
	next := Decision{
		status = .Unchanged,
		survivors = storage[:kept],
		removed = storage[kept:],
		index = min(before, kept - 1),
		revision = revision,
		storage = storage,
		allocator = allocator,
	}
	next.version = next.survivors[next.index]
	if dropped > 0 {
		next.status = .Applied
		next.revision = revision + 1
	}
	return next
}

release :: proc(decision: ^Decision) {
	if decision == nil {
		return
	}
	if decision.storage != nil {
		delete(decision.storage, decision.allocator)
	}
	decision^ = {}
}

// Apply one recorded removal set to a branch in place, keeping order. removed
// must be ascending branch members other than the base and the cursor. A
// refusal leaves the branch untouched.
remove :: proc "contextless" (branch: []i64, index: int, removed: []i64) -> (count, cursor: int, ok: bool) {
	if index < 0 || index >= len(branch) || len(removed) < 1 || len(removed) >= len(branch) {
		return 0, 0, false
	}
	next := 0
	for sequence, position in branch {
		if next < len(removed) && sequence == removed[next] {
			if position == 0 || position == index {
				return 0, 0, false
			}
			next += 1
		}
	}
	if next != len(removed) {
		return 0, 0, false
	}
	next = 0
	for position in 0 ..< len(branch) {
		sequence := branch[position]
		if next < len(removed) && sequence == removed[next] {
			next += 1
			continue
		}
		if position == index {
			cursor = count
		}
		branch[count] = sequence
		count += 1
	}
	return count, cursor, true
}
