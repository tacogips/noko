// Decisions over retained record versions. The store and the model replay call
// these. They perform no IO.
package memoryrecords

import "core:mem"
import "core:strings"

// Room for the envelope around one row.
MAX_SNAPSHOT_BYTES :: MAX_ROW_BYTES + 8192

version_verb :: proc(v: Verb) -> bool {
	switch v {
	case .History, .Show_Version, .Restore_Version, .Undo, .Redo, .Retire_History:
		return true
	case .Save, .Load, .Update, .Search, .Tags, .Related_Ids, .Metadata:
	}
	return false
}

// A direct caller may constrain the owner of any version command. Retirement
// requires the complete selector.
@(private)
valid_version_command :: proc(cmd: ^Command) -> bool {
	v := cmd.verb
	retire := v == .Retire_History
	if cmd.record_id <= 0 || cmd.payload != "" || len(cmd.related) != 0 || len(cmd.files) != 0 || len(cmd.patterns) != 0 || cmd.files_mode != .Keep {
		return false
	}
	if cmd.workflow != "" && !valid_text(cmd.workflow) {
		return false
	}
	if cmd.has_node && (cmd.workflow == "" || !valid_text(cmd.node)) {
		return false
	}
	if retire {
		if cmd.workflow == "" || !cmd.has_node || len(cmd.tags) < 1 || len(cmd.tags) > MAX_ITEMS {
			return false
		}
		for t in cmd.tags {
			if !valid_text(t) {
				return false
			}
		}
	} else if len(cmd.tags) != 0 || cmd.dry_run {
		return false
	}
	wants_version := v == .Show_Version || v == .Restore_Version
	wants_head := v == .Restore_Version || v == .Undo || v == .Redo || retire
	if (cmd.version > 0) != wants_version || cmd.version < 0 {
		return false
	}
	if (cmd.expected_head > 0) != wants_head || cmd.expected_head < 0 {
		return false
	}
	if (cmd.through_version > 0) != retire || cmd.through_version < 0 {
		return false
	}
	if v == .History {
		return cmd.before_version >= 0 && cmd.limit >= 1 && cmd.limit <= MAX_HISTORY_LIMIT
	}
	return cmd.before_version == 0
}

Move_Status :: enum u8 {
	Accept,
	Conflict,
	Missing,
	Exhausted,
	Corrupt,
}

// head is the new head on Accept and the unchanged input otherwise. parent is
// set only by a restore, which appends.
Move :: struct {
	status: Move_Status,
	head:   Head,
	parent: i64,
}

valid_head :: proc(h: Head) -> bool {
	return h.current >= 1 && h.current <= h.last && h.last <= h.revision
}

// The expected head is compared with the selected version, never the revision.
fence :: proc(head: Head, expected: i64) -> Move_Status {
	if !valid_head(head) {
		return .Corrupt
	}
	selected := head.revision if MUTANT == "fence" else head.current
	return .Accept if expected == selected else .Conflict
}

// Undo moves to the stored parent. target is zero when there is none.
decide_undo :: proc(head: Head, expected, target: i64) -> Move {
	if status := fence(head, expected); status != .Accept {
		return Move{status = status, head = head}
	}
	if target == 0 {
		return Move{status = .Missing, head = head}
	}
	if target < 1 || target >= head.current {
		return Move{status = .Corrupt, head = head}
	}
	return move_to(head, target)
}

// Redo moves to a later direct child. target is zero when there is none.
decide_redo :: proc(head: Head, expected, target: i64) -> Move {
	if status := fence(head, expected); status != .Accept {
		return Move{status = status, head = head}
	}
	if target == 0 {
		return Move{status = .Missing, head = head}
	}
	if target <= head.current || target > head.last {
		return Move{status = .Corrupt, head = head}
	}
	return move_to(head, target)
}

@(private)
move_to :: proc(head: Head, target: i64) -> Move {
	if head.revision == max(i64) {
		return Move{status = .Exhausted, head = head}
	}
	return Move{status = .Accept, head = Head{target, head.last, head.revision + 1}}
}

// Restore appends a fresh version above the high water mark.
decide_restore :: proc(head: Head, expected: i64) -> Move {
	if status := fence(head, expected); status != .Accept {
		return Move{status = status, head = head}
	}
	base := head.current if MUTANT == "append" else head.last
	if base == max(i64) || head.revision == max(i64) {
		return Move{status = .Exhausted, head = head}
	}
	fresh := Head{base + 1, max(head.last, base + 1), head.revision + 1}
	return Move{status = .Accept, head = fresh, parent = head.current}
}

// One step of the greatest direct child scan. best is zero before any child.
redo_pick :: proc(best, version, parent, current: i64) -> i64 {
	child := parent == current
	if MUTANT == "redo" {
		child = version > current
	}
	return version if child && version > best else best
}

// The exclusive upper bound of a history page. Zero means no bound.
history_admits :: proc(version, before: i64) -> bool {
	return before == 0 || version < before
}

// The selected version is never retired.
retires :: proc(version, current, through: i64) -> bool {
	return version <= through && version != current
}

retirement_writes :: proc(dry_run: bool) -> bool {
	return MUTANT == "preview" || !dry_run
}

// Exact workflow and node, and every requested tag among the current tags.
scope_matches :: proc(r: Record, workflow, node: string, tags: []string) -> bool {
	if r.workflow != workflow || !r.has_node || r.node != node || len(tags) == 0 {
		return false
	}
	found := 0
	for want in tags {
		for have in r.tags {
			if want == have {
				found += 1
				break
			}
		}
	}
	if MUTANT == "anytag" {
		return found > 0
	}
	return found == len(tags)
}

// Identity, owner, node and registration stay. The content comes from the snapshot.
apply_snapshot :: proc(visible, snapshot: Record) -> Record {
	out := visible
	out.payload = snapshot.payload
	out.tags = snapshot.tags
	out.related = snapshot.related
	if MUTANT != "partial" {
		out.files = snapshot.files
	}
	return out
}

same_subject :: proc(a, b: Record) -> bool {
	return a.id == b.id && a.memory_id == b.memory_id && a.workflow == b.workflow && a.has_node == b.has_node && a.node == b.node && a.registered_at == b.registered_at
}

// Decode one stored snapshot. Only the exact spelling of write_sorted_record is
// accepted. The result borrows allocations of allocator, which the caller
// releases as a whole.
decode_snapshot :: proc(text: string, allocator: mem.Allocator) -> (r: Record, err: Json_Error) {
	doc := parse_bounded(text, MAX_SNAPSHOT_BYTES, MAX_JSON_DEPTH + 1, MAX_JSON_VALUES + 4 * MAX_ITEMS, allocator) or_return
	if doc.nodes[0].kind != .Object {
		return {}, .Invalid
	}
	seen := 0
	for child := doc.nodes[0].first; child != 0; child = doc.nodes[child].next {
		kind := doc.nodes[child].kind
		ok := true
		switch doc_key(&doc, child) {
		case "files":
			r.files = snapshot_strings(&doc, child, allocator) or_return
			for f in r.files {
				ok &&= valid_file(f)
			}
		case "memoryId":
			r.memory_id = doc_text(&doc, child)
			ok = kind == .String && valid_memory_id(r.memory_id)
		case "nodeId":
			if kind != .Null {
				r.node, r.has_node = doc_text(&doc, child), true
				ok = kind == .String && valid_text(r.node)
			}
		case "payload":
			r.payload = snapshot_payload(&doc, child, len(text), allocator) or_return
		case "recordId":
			r.id, ok = parse_positive(doc_text(&doc, child))
			ok &&= kind == .Integer
		case "registeredAt":
			r.registered_at = doc_text(&doc, child)
			ok = kind == .String && valid_timestamp(r.registered_at)
		case "relatedRecordIds":
			r.related = snapshot_ids(&doc, child, allocator) or_return
		case "tags":
			r.tags = snapshot_strings(&doc, child, allocator) or_return
			for t in r.tags {
				ok &&= valid_text(t)
			}
		case "workflowId":
			r.workflow = doc_text(&doc, child)
			ok = kind == .String && valid_text(r.workflow)
		case:
			ok = false
		}
		if !ok {
			return {}, .Invalid
		}
		seen += 1
	}
	if seen != 9 {
		return {}, .Invalid
	}
	// The round trip rejects repeated, missing and reordered members.
	buf, berr := make([]u8, len(text) + 1, allocator)
	if berr != nil {
		return {}, .Resource
	}
	b := strings.builder_from_bytes(buf)
	write_sorted_record(&b, r)
	if strings.to_string(b) != text {
		return {}, .Invalid
	}
	return r, .None
}

// Payload limits apply to the payload alone, not to its envelope.
@(private)
snapshot_payload :: proc(doc: ^Doc, at: i32, size: int, allocator: mem.Allocator) -> (payload: string, err: Json_Error) {
	buf, berr := make([]u8, size, allocator)
	scratch, serr := make([]i32, doc.count, allocator)
	if berr != nil || serr != nil {
		return "", .Resource
	}
	b := strings.builder_from_bytes(buf)
	if !emit(doc, at, &b, scratch, 0) {
		return "", .Invalid
	}
	spelled := strings.to_string(b)
	payload = canonicalize(spelled, allocator) or_return
	if payload != spelled {
		return "", .Invalid
	}
	return payload, .None
}

@(private)
snapshot_ids :: proc(doc: ^Doc, at: i32, allocator: mem.Allocator) -> (list: []i64, err: Json_Error) {
	if doc.nodes[at].kind != .Array {
		return nil, .Invalid
	}
	out, aerr := make([]i64, MAX_ITEMS, allocator)
	if aerr != nil {
		return nil, .Resource
	}
	n := 0
	for entry := doc.nodes[at].first; entry != 0; entry = doc.nodes[entry].next {
		id, ok := parse_positive(doc_text(doc, entry))
		if !ok || doc.nodes[entry].kind != .Integer || n >= MAX_ITEMS {
			return nil, .Invalid
		}
		out[n] = id
		n += 1
	}
	return out[:n], .None
}

@(private)
snapshot_strings :: proc(doc: ^Doc, at: i32, allocator: mem.Allocator) -> (list: []string, err: Json_Error) {
	if doc.nodes[at].kind != .Array {
		return nil, .Invalid
	}
	out, aerr := make([]string, MAX_ITEMS, allocator)
	if aerr != nil {
		return nil, .Resource
	}
	n := 0
	for entry := doc.nodes[at].first; entry != 0; entry = doc.nodes[entry].next {
		if doc.nodes[entry].kind != .String || n >= MAX_ITEMS {
			return nil, .Invalid
		}
		out[n] = doc_text(doc, entry)
		n += 1
	}
	return out[:n], .None
}
