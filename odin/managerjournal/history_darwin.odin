#+build darwin
package managerjournal

// The complete, bounded history of one claim with each original payload, and
// the owner-wide claim lookup that only hints at a run
// (docs/migration/noko-graphql-manager-operations.md).

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import mp "../managerpolicy"

// A longer history is refused, never truncated.
HISTORY_MAX :: 64

// One publication with the inputs of the send it carries. An empty manager
// means the send named none; an empty body or node means it was absent.
Entry :: struct {
	using message:        Message,
	manager:              string,
	actions, attachments: bool, // an explicit empty array was supplied
}

History :: struct {
	code:  mp.Code,
	found: bool,
	rows:  [HISTORY_MAX]Entry,
	count: int,
}

history_destroy :: proc(h: ^History, allocator := context.allocator) {
	for i in 0 ..< h.count {
		message_destroy(&h.rows[i].message, allocator)
		delete(h.rows[i].manager, allocator)
	}
	h^ = {}
}

@(private)
history_fail :: proc(out: ^History, allocator := context.allocator) {
	history_destroy(out, allocator)
	out.code = .Unavailable
}

// Whether this run holds the named claim with intact links. trusted=false means
// the stored evidence is damaged or changed.
@(private)
claim_held :: proc(db: rawptr, ev: ^Evidence, manager: string) -> (claimed, trusted: bool) {
	run_buf: [24]u8
	run := fmt.bprintf(run_buf[:], "%d", ev.run_id)
	{
		stmt, prepared := prepare(db, "SELECT binding FROM claims WHERE manager=?1 AND run=?2", {manager, run})
		if !prepared { return false, false }
		defer _ = sqlite3_finalize(stmt)
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE { return false, true }
		if rc != SQLITE_ROW { return false, false }
		binding, binding_ok := column_bytes(stmt, 0, SQLITE_BLOB)
		if !binding_ok || string(binding) != string(ev.binding) { return false, false }
	}
	return true, links_ok(db, ev, manager)
}

// A requeue copies its source, so the inputs are those of the send at the root
// of the source chain. False when they cannot be recovered or disagree.
@(private)
original :: proc(db: rawptr, manager: string, entry: ^Entry, allocator := context.allocator) -> bool {
	at_buf: [mp.ID_MAX]u8
	if len(entry.id) > len(at_buf) { return false }
	at := string(at_buf[:copy(at_buf[:], entry.id)])
	for _ in 0 ..< HISTORY_MAX {
		stmt, prepared := prepare(db, "SELECT p.source, r.request FROM publications p JOIN receipts r ON r.publication=p.id WHERE p.manager=?1 AND p.id=?2", {manager, at})
		if !prepared { return false }
		defer _ = sqlite3_finalize(stmt)
		if sqlite3_step(stmt) != SQLITE_ROW { return false }
		source, source_ok := column_bytes(stmt, 0, SQLITE_TEXT)
		frame, frame_ok := column_bytes(stmt, 1, SQLITE_BLOB)
		if !source_ok || !frame_ok { return false }
		recorded, parsed := mp.intent(frame)
		if !parsed { return false }
		if recorded.op == .Send {
			if recorded.body != entry.body || recorded.node != entry.node { return false }
			named, err := strings.clone(recorded.manager, allocator)
			if err != nil { return false }
			entry.manager = named
			entry.actions, entry.attachments = recorded.actions, recorded.attachments
			return true
		}
		if len(source) == 0 || len(source) > len(at_buf) { return false }
		at = string(at_buf[:copy(at_buf[:], source)])
	}
	return false
}

// Every publication of one named claim of this run, in order, in one snapshot.
// A missing claim is found=false. out must be empty.
history :: proc(ev: ^Evidence, manager: string, out: ^History, allocator := context.allocator) {
	if !mp.opaque_ok(manager, mp.ID_MAX) {
		out.code = .Invalid_Input
		return
	}
	db, state := open_ledger(ev)
	if state == .Bad {
		out.code = .Unavailable
		return
	}
	if state == .Absent { return }
	defer _ = sqlite3_close(db)
	if !execute_sql(db, "BEGIN") {
		out.code = .Unavailable
		return
	}
	defer rollback(db)
	claimed, trusted := claim_held(db, ev, manager)
	if !trusted {
		out.code = .Unavailable
		return
	}
	if !claimed { return }
	stmt, prepared := prepare(db, MESSAGE_COLUMNS + "WHERE manager=?1 ORDER BY ord", {manager})
	if !prepared {
		out.code = .Unavailable
		return
	}
	defer _ = sqlite3_finalize(stmt)
	out.found = true
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE { return }
		if rc != SQLITE_ROW || out.count == HISTORY_MAX {
			history_fail(out, allocator)
			return
		}
		message, ok := read_message(stmt, allocator)
		if !ok {
			history_fail(out, allocator)
			return
		}
		entry := &out.rows[out.count]
		entry.message = message
		out.count += 1
		if !original(db, manager, entry, allocator) {
			history_fail(out, allocator)
			return
		}
	}
}

// The run that claims a public manager name. The answer is only a hint: the
// caller must borrow that run and read under its owner lock. A missing ledger or
// claim is found=false and creates nothing. ok=false means untrusted storage.
// The caller has already checked the root spelling.
locate :: proc(root, manager: string) -> (run: u64, found, ok: bool) {
	if !mp.opaque_ok(manager, mp.ID_MAX) { return 0, false, false }
	path: [1100]u8
	if len(root) == 0 || len(root) >= len(path) { return 0, false, false }
	copy(path[:], root)
	fd := posix.open(cstring(&path[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 { return 0, false, false }
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || u32(st.st_uid) != u32(posix.geteuid()) { return 0, false, false }
	ev := Evidence{root = root, root_fd = i32(fd), root_device = u64(u32(st.st_dev)), root_inode = u64(st.st_ino)}
	db, state := open_ledger(&ev)
	if state == .Bad { return 0, false, false }
	if state == .Absent { return 0, false, true }
	defer _ = sqlite3_close(db)
	stmt, prepared := prepare(db, "SELECT run FROM claims WHERE manager=?1", {manager})
	if !prepared { return 0, false, false }
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE { return 0, false, true }
	if rc != SQLITE_ROW { return 0, false, false }
	text, text_ok := column_bytes(stmt, 0, SQLITE_TEXT)
	if !text_ok { return 0, false, false }
	id, valid := mp.decimal(string(text))
	if !valid { return 0, false, false }
	return id, true, true
}
