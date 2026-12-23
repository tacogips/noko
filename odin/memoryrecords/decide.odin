// Production decisions. The store and the model replay call these and nothing
// else decides ownership, versions, files, order, budgets or filters.
package memoryrecords

import "core:strings"

// Selected version, high water version and count of accepted writes.
Head :: struct {
	current:  i64,
	last:     i64,
	revision: i64,
}

Write_Status :: enum u8 {
	Accept,
	Not_Owner,
	Bad_Link,
	Exhausted,
	Corrupt,
}

// head is the new head on Accept and the unchanged input otherwise. parent is
// zero for a first version.
Write :: struct {
	status: Write_Status,
	head:   Head,
	parent: i64,
}

// Exact workflow and, when the caller constrains it, exact node.
owns :: proc(owner: string, owner_node: string, owner_has_node: bool, workflow: string, node: string, has_node: bool) -> bool {
	if MUTANT == "owner" {
		return true
	}
	return owner == workflow && (!has_node || (owner_has_node && owner_node == node))
}

// A link resolves only to an existing record of the same workflow.
link_resolves :: proc(found: bool, target_workflow: string, workflow: string) -> bool {
	return found && target_workflow == workflow
}

decide_save :: proc(last_id: i64, links_ok: bool) -> (id: i64, write: Write) {
	if !links_ok {
		return 0, Write{status = .Bad_Link}
	}
	if last_id < 0 {
		return 0, Write{status = .Corrupt}
	}
	if last_id == max(i64) {
		return 0, Write{status = .Exhausted}
	}
	return last_id + 1, Write{status = .Accept, head = Head{1, 1, 1}}
}

decide_update :: proc(head: Head, owned: bool, links_ok: bool) -> Write {
	if !owned {
		return Write{status = .Not_Owner, head = head}
	}
	if !links_ok {
		return Write{status = .Bad_Link, head = head}
	}
	if head.current < 1 || head.current > head.last || head.revision < 1 {
		return Write{status = .Corrupt, head = head}
	}
	base := head.current if MUTANT == "reuse" else head.last
	if base == max(i64) || head.revision == max(i64) {
		return Write{status = .Exhausted, head = head}
	}
	next := Head{current = base + 1, last = max(head.last, base + 1), revision = head.revision + 1}
	return Write{status = .Accept, head = next, parent = head.current}
}

resolve_files :: proc(mode: Files_Mode, old, new: []string) -> []string {
	switch mode {
	case .Keep:
		if MUTANT == "files" {
			return nil
		}
		return old
	case .Replace:
		return new
	case .Clear:
		return nil
	}
	return nil
}

// Stored bytes of one row, the unit of every scan budget and write ceiling.
row_bytes :: proc(payload, tags, related, files, node, registered_at: string) -> i64 {
	return i64(len(payload)) + i64(len(tags)) + i64(len(related)) + i64(len(files)) + i64(len(node)) + i64(len(registered_at))
}

// Newest registration first, then the larger numeric ID.
precedes :: proc(a_time: string, a_id: i64, b_time: string, b_id: i64) -> bool {
	if a_time != b_time {
		return a_time > b_time
	}
	if MUTANT == "ties" {
		return a_id < b_id
	}
	return a_id > b_id
}

Scan :: struct {
	max_rows: int,
	max_bytes: i64,
	max_row:   i64,
	rows:      int,
	bytes:     i64,
	selected:  int,
}

default_scan :: proc() -> Scan {
	return Scan{max_rows = MAX_SCAN_ROWS, max_bytes = MAX_SCAN_BYTES, max_row = MAX_ROW_BYTES}
}

// Charge a visited candidate before any filter sees its content.
charge :: proc(s: ^Scan, n: i64) -> bool {
	if s.rows >= s.max_rows || n < 0 || n > s.max_row || n > s.max_bytes - s.bytes {
		return false
	}
	if MUTANT != "charge" {
		s.rows += 1
		s.bytes += n
	}
	return true
}

// Count one selected record.
note_selected :: proc(s: ^Scan, n: i64) {
	s.selected += 1
	if MUTANT == "charge" {
		s.rows += 1
		s.bytes += n
	}
}

Admit :: enum u8 {
	Select,
	Skip,
	Oversized,
}

// Any tag and any related ID within a group, both groups required. The size
// ceiling then applies before any literal pattern is searched.
admit :: proc(cmd: ^Command, tags: []string, related: []i64, payload: string) -> Admit {
	if len(cmd.tags) > 0 {
		hit := false
		search_tags: for want in cmd.tags {
			for have in tags {
				if want == have {
					hit = true
					break search_tags
				}
			}
		}
		if !hit {
			return .Skip
		}
	}
	if len(cmd.related) > 0 {
		hit := false
		search_links: for want in cmd.related {
			for have in related {
				if want == have {
					hit = true
					break search_links
				}
			}
		}
		if !hit {
			return .Skip
		}
	}
	if len(payload) > cmd.max_payload {
		return .Oversized
	}
	if len(cmd.patterns) == 0 {
		return .Select
	}
	for p in cmd.patterns {
		if strings.contains(payload, p) {
			return .Select
		}
	}
	return .Skip
}
