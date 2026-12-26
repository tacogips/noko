#+build darwin
package cache

// Protection follows a snapshot of references. Both paths validate every
// referenced revision before the first update, inside the caller's writer
// transaction. reconcile replies, so it keeps the rows it reports. The
// reconciliation inside a put replies with nothing and writes one page at a time.

import policy "../cachepolicy"
import "core:slice"
import "core:strings"

// ---- reference snapshots

@(private)
References :: struct {
	order:    []string, // composed keys in binary order
	revision: map[string]string,
}

@(private)
Node :: struct {
	value: policy.Value,
	depth: int,
}

@(private)
collect_references :: proc(text, scope: string) -> (refs: References, err: Error) {
	snapshot, ok := policy.parse(text)
	if !ok || (snapshot.kind != .Object && snapshot.kind != .Array) {
		return refs, .Invalid
	}
	wanted, wanted_ok := nfc(scope)
	if !wanted_ok {
		return refs, .Io
	}
	stack: [dynamic]Node
	append(&stack, Node{snapshot, 0})
	order: [dynamic]string
	nodes := 0
	for len(stack) > 0 {
		node := pop(&stack)
		nodes += 1
		if node.depth > policy.MAX_REFERENCE_DEPTH || nodes > policy.MAX_NODES {
			return refs, .Invalid
		}
		value := node.value
		#partial switch value.kind {
		case .Object:
			key, has_key := policy.member(value, "key")
			revision, has_revision := policy.member(value, "revision")
			if !has_key || !has_revision {
				for m in policy.sorted_members(value.members) {
					append(&stack, Node{m.value, node.depth + 1})
				}
				continue
			}
			other, has_scope := policy.member(value, "scope")
			if has_scope && other.kind == .String {
				theirs, converted := nfc(other.text)
				if !converted {
					return refs, .Io
				}
				if theirs != wanted {
					continue
				}
			}
			if key.kind != .String || revision.kind != .String || !policy.valid_name(key.text, 1024) || !policy.valid_revision(revision.text) {
				return refs, .Invalid
			}
			composed, converted := nfc(key.text)
			if !converted {
				return refs, .Io
			}
			if old, found := refs.revision[composed]; found {
				if old != revision.text {
					return refs, .Revision_Conflict
				}
				continue
			}
			refs.revision[composed] = revision.text
			append(&order, composed)
			if len(order) > policy.MAX_REFERENCES {
				return refs, .Invalid
			}
		case .Array:
			for item in value.items {
				append(&stack, Node{item, node.depth + 1})
			}
		}
	}
	slice.sort(order[:])
	refs.order = order[:]
	return
}

// One row whose protection differs from what the references ask for, under its
// stored spelling. Only a row that changes is copied.
@(private)
Change :: struct {
	scope, key: string,
	protect:    bool,
}

// The composed form of a stored key: composition at most triples its bytes.
@(private)
COMPOSED_KEY_BYTES :: 3 * 1024

// Where the composed key of a stored row stands among the references.
@(private)
find_reference :: proc(refs: References, stored: string, buffer: []u8) -> (at: int, retained: bool, err: Error) {
	composed, converted := nfc_into(stored, buffer)
	if !converted {
		return 0, false, .Io
	}
	at, retained = slice.binary_search(refs.order, composed)
	return
}

// What a referenced row must hold before any protection changes. column is
// fetched_ms, followed by revision and byte_count.
@(private)
check_retained :: proc(stmt: rawptr, column: i32, expected: string) -> Error {
	fetched := column_int(stmt, column) or_return
	revision := column_view(stmt, column + 1) or_return
	bytes := column_int(stmt, column + 2) or_return
	if fetched < 0 || fetched > policy.MAXIMUM_TIME_MS || bytes < 0 {
		return .Foreign_Database
	}
	return .Revision_Conflict if policy.check_revision(true, revision, expected, true) == .Conflict else .None
}

// Write the protection of exactly one row under its stored spelling.
@(private)
set_protection :: proc(db: rawptr, scope, key: string, protect: bool, arena: ^Arena) -> Error {
	changed := execute(db, "UPDATE cache_entries SET protected=?3 WHERE scope=?1 COLLATE BINARY AND key=?2 COLLATE BINARY", scope, key, flag_value(protect)) or_return
	if changed != 1 {
		return .Io
	}
	when CACHE_FAULTS {
		if probe := arena.probe; probe != nil {
			probe.updated += 1
			if probe.updated == probe.fail_after_update {
				probe.failed_after_update = true
				return .Io
			}
		}
	}
	return .None
}

// Count one report toward a lower bound of the encoded reply and say whether the
// reply can still fit its frame. The exact check follows the whole result.
@(private)
reportable :: proc(encoded: ^int, key, status: string) -> bool {
	encoded^ += len(`{"key":"","status":""}`) + len(key) + len(status)
	return encoded^ <= MAXIMUM_FRAME_BYTES
}

// Protect exactly the referenced rows of scope and report into out. One scan
// checks every referenced revision and collects the changes, which are written
// after it has ended, so a conflict changes nothing. Scratch follows the
// references and the reported rows, which the frame bounds.
@(private)
reconcile_rows :: proc(db: rawptr, scope: string, refs: References, out: ^[dynamic]Lookup, arena: ^Arena) -> Error {
	held := make([]bool, len(refs.order))
	if len(held) != len(refs.order) {
		return .Io
	}
	changes: [dynamic]Change
	encoded := 0
	{
		stmt := prepare(db, "SELECT scope,key,protected,fetched_ms,revision,byte_count FROM cache_entries WHERE cache_nfc(scope)=cache_nfc(?1) ORDER BY key", scope) or_return
		defer finalize(stmt)
		buffer: [COMPOSED_KEY_BYTES]u8
		spelled: string // the copy of the last changed scope spelling
		for {
			found := step(stmt) or_return
			if !found {
				break
			}
			// lifetime: SQLite owns the views until the next step.
			view := column_view(stmt, 1) or_return
			flag := column_int(stmt, 2) or_return
			at, retained := find_reference(refs, view, buffer[:]) or_return
			if retained {
				check_retained(stmt, 3, refs.revision[refs.order[at]]) or_return
				held[at] = true
			}
			if retained == (flag != 0) {
				continue
			}
			status := "protected" if retained else "released"
			// An oversized reply keeps nothing more, but later references are
			// still checked.
			if !reportable(&encoded, view, status) {
				continue
			}
			other := column_view(stmt, 0) or_return
			if other != spelled {
				spelled = column_string(stmt, 0) or_return
			}
			key := column_string(stmt, 1) or_return
			append(&changes, Change{spelled, key, retained})
			append(out, Lookup{key = key, status = status})
		}
	}
	for change in changes {
		set_protection(db, change.scope, change.key, change.protect, arena) or_return
	}
	for key, i in refs.order {
		if !held[i] && reportable(&encoded, key, "missing") {
			append(out, Lookup{key = key, status = "missing", reason = "notFound"})
		}
	}
	return .Oversized if encoded > MAXIMUM_FRAME_BYTES else .None
}

// ---- inside a put

// Rows of the scope read before their statement ends and they are written.
RECONCILE_PAGE :: 64

// The changed rows of one page and the last pair read, where the next page
// starts. Every builder keeps its capacity, so scratch follows the page size and
// the longest name, not the number of rows.
@(private)
Reconcile_Page :: struct {
	count:                int,
	scopes:               [RECONCILE_PAGE]strings.Builder,
	keys:                 [RECONCILE_PAGE]strings.Builder,
	protect:              [RECONCILE_PAGE]bool,
	last_scope, last_key: strings.Builder,
}

// Every referenced revision, before the first protection changes. A missing
// reference is no conflict.
@(private)
check_references :: proc(db: rawptr, scope: string, refs: References) -> Error {
	stmt := prepare(db, "SELECT key,fetched_ms,revision,byte_count FROM cache_entries WHERE cache_nfc(scope)=cache_nfc(?1)", scope) or_return
	defer finalize(stmt)
	buffer: [COMPOSED_KEY_BYTES]u8
	for {
		found := step(stmt) or_return
		if !found {
			return .None
		}
		// lifetime: SQLite owns the view until the next step.
		view := column_view(stmt, 0) or_return
		at, retained := find_reference(refs, view, buffer[:]) or_return
		if retained {
			check_retained(stmt, 1, refs.revision[refs.order[at]]) or_return
		}
	}
}

// Read the next rows of scope in binary (scope, key) order into page. The page
// starts strictly after the last pair read, changed or not, under any spelling
// of the scope. prepare copies the pair before the builders are reused.
@(private)
read_changes :: proc(db: rawptr, scope: string, refs: References, page: ^Reconcile_Page) -> (read: int, err: Error) {
	page.count = 0
	// The empty pair is below every stored one, whose names are not empty.
	stmt := prepare(db, "SELECT scope,key,protected FROM cache_entries WHERE (scope,key)>(?1 COLLATE BINARY,?2 COLLATE BINARY) AND cache_nfc(scope)=cache_nfc(?3) ORDER BY scope COLLATE BINARY,key COLLATE BINARY LIMIT ?4", strings.to_string(page.last_scope), strings.to_string(page.last_key), scope, i64(RECONCILE_PAGE)) or_return
	defer finalize(stmt)
	buffer: [COMPOSED_KEY_BYTES]u8
	for read < RECONCILE_PAGE {
		found := step(stmt) or_return
		if !found {
			break
		}
		read += 1
		// Only a full page has a successor.
		if read == RECONCILE_PAGE {
			_ = keep_candidate(&page.last_scope, stmt, 0) or_return
			_ = keep_candidate(&page.last_key, stmt, 1) or_return
		}
		// lifetime: SQLite owns the view until the next step.
		view := column_view(stmt, 1) or_return
		flag := column_int(stmt, 2) or_return
		_, retained := find_reference(refs, view, buffer[:]) or_return
		if retained == (flag != 0) {
			continue
		}
		_ = keep_candidate(&page.scopes[page.count], stmt, 0) or_return
		_ = keep_candidate(&page.keys[page.count], stmt, 1) or_return
		page.protect[page.count] = retained
		page.count += 1
	}
	return read, .None
}

// Protect exactly the referenced rows of scope without a reply, so no number of
// releases is refused. All revisions are checked first. Each page is read to its
// end before its rows are written.
@(private)
reconcile_nested :: proc(db: rawptr, scope: string, refs: References, arena: ^Arena) -> Error {
	if len(refs.order) > 0 {
		check_references(db, scope, refs) or_return
	}
	// lifetime: the operation arena owns the page and its builders.
	page := new(Reconcile_Page)
	if page == nil {
		return .Io
	}
	for {
		read := read_changes(db, scope, refs, page) or_return
		for i in 0 ..< page.count {
			set_protection(db, strings.to_string(page.scopes[i]), strings.to_string(page.keys[i]), page.protect[i], arena) or_return
		}
		if read < RECONCILE_PAGE {
			return .None
		}
	}
}
