#+test
package researchstore

import rs ".."
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
CONTROL_THREAD :: "01a2bad8-0000-7000-8000-000000000001"
@(private = "file")
CONTROL_ASK :: "01a2bad8-0000-7000-8000-000000000002"
@(private = "file")
CONTROL_CANCEL :: "01a2bad8-0000-7000-8000-000000000003"
@(private = "file")
CONTROL_REMOVE :: "01a2bad8-0000-7000-8000-000000000004"
@(private = "file")
CONTROL_RETRY :: "01a2bad8-0000-7000-8000-000000000005"
@(private = "file")
CONTROL_DIGEST :: "sha256-v1:0100000000000000000000000000000000000000000000000000000000000000"
@(private = "file")
CONTROL_KEY :: "run:v1:7:3:0100000000000000000000000000000000000000000000000000000000000000:0200000000000000000000000000000000000000000000000000000000000000"

@(private = "file")
control_ref :: proc(text: string) -> rs.Thread_Ref {
	ref, ok := rs.thread_ref_parse(text)
	assert(ok)
	return ref
}

@(private = "file")
control_folder :: proc(t: ^testing.T) -> string {
	path, err := os.make_directory_temp("", "control-*", context.allocator)
	testing.expect(t, err == nil)
	name, alloc_err := strings.clone_to_cstring(path, context.temp_allocator)
	testing.expect(t, alloc_err == nil)
	testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	return path
}

@(private = "file", thread_local)
clock_ms: i64
@(private = "file", thread_local)
race_root: string
@(private = "file", thread_local)
race_result: Error

@(private = "file")
control_clock :: proc() -> i64 {return clock_ms}

@(private = "file")
cancel_before_writer :: proc() {
	before_writer = nil
	_, race_result = cancel_attempt(race_root, 7, control_ref(CONTROL_THREAD), control_ref(CONTROL_ASK), control_ref(CONTROL_CANCEL))
}

@(test)
control_cancellation_and_publication_serialize :: proc(t: ^testing.T) {
	root := control_folder(t)
	defer delete(root)
	defer os.remove_all(root)
	ref := control_ref(CONTROL_THREAD)
	ask := Request{id = CONTROL_ASK, owner = 7, input = CONTROL_DIGEST}
	commit := Ask_Commit{ref = ref, topic = "topic:ops", question = "held", answer = "answer", now_ms = 100}
	if !testing.expect_value(t, create_handoff(root, 7, ref, commit.topic, "first", 100), Error.None) {return}
	if !testing.expect_value(t, begin_attempt(root, ask, ref, commit.topic, 0, false, ""), Error.None) {return}

	race_root = root
	defer race_root = ""
	before_writer = cancel_before_writer
	defer before_writer = nil
	testing.expect_value(t, commit_tracked_ask(root, ask, commit, {}), Error.Cancelled)
	testing.expect_value(t, race_result, Error.None)
	repeat, re := cancel_attempt(root, 7, ref, control_ref(CONTROL_ASK), control_ref(CONTROL_RETRY))
	testing.expect_value(t, re, Error.None)
	testing.expect_value(t, repeat, control_ref(CONTROL_CANCEL))
	prior, pe := receipt(root, CONTROL_CANCEL)
	defer receipt_release(&prior)
	testing.expect_value(t, pe, Error.None)
	testing.expect_value(t, prior.status, rs.Receipt_Status.Done)

	ask.id = CONTROL_RETRY
	testing.expect_value(t, begin_attempt(root, ask, ref, commit.topic, 0, false, ""), Error.None)
	testing.expect_value(t, commit_tracked_ask(root, ask, commit, {}), Error.None)
	_, ce := cancel_attempt(root, 7, ref, control_ref(CONTROL_RETRY), control_ref(CONTROL_REMOVE))
	testing.expect_value(t, ce, Error.Conflict)
	state, poll_error := poll_attempt(root, ask, ref)
	testing.expect_value(t, poll_error, Error.None)
	testing.expect_value(t, state, rs.Attempt_State.Published)
}

@(test)
control_expiry_removal_and_retained_keys :: proc(t: ^testing.T) {
	root := control_folder(t)
	defer delete(root)
	defer os.remove_all(root)
	clock_ms = 1
	attempt_clock = control_clock
	defer attempt_clock = nil

	ref := control_ref(CONTROL_THREAD)
	ask := Request{id = CONTROL_ASK, owner = 7, input = CONTROL_DIGEST}
	commit := Ask_Commit{ref = ref, topic = "topic:ops", question = "held", answer = "answer",
		create = true, now_ms = 100, cited = {CONTROL_KEY}}
	if !testing.expect_value(t, begin_attempt(root, ask, ref, commit.topic, 0, true, CONTROL_KEY), Error.None) {return}
	testing.expect_value(t, commit_tracked_ask(root, ask, commit, {}), Error.None)
	snapshot, read := load(root, 7, ref)
	defer snapshot_release(&snapshot)
	if testing.expect_value(t, read, Error.None) && testing.expect_value(t, len(snapshot.turns), 2) {
		testing.expect_value(t, snapshot.turns[1].cited[0], CONTROL_KEY)
	}
	ask.id = CONTROL_RETRY
	commit.create, commit.revision, commit.cited = false, 1, nil
	testing.expect_value(t, begin_attempt(root, ask, ref, commit.topic, 1, false, ""), Error.None)
	_, blocked := remove_thread(root, 7, ref, control_ref(CONTROL_REMOVE))
	testing.expect_value(t, blocked, Error.Conflict)
	clock_ms = 0
	_, rollback := poll_attempt(root, ask, ref)
	testing.expect_value(t, rollback, Error.Conflict)
	clock_ms = LEASE_MS + 1
	testing.expect_value(t, commit_tracked_ask(root, ask, commit, {}), Error.Expired)
	id, removed := remove_thread(root, 7, ref, control_ref(CONTROL_REMOVE))
	testing.expect_value(t, removed, Error.None)
	testing.expect_value(t, id, control_ref(CONTROL_REMOVE))
	hidden, absent := load(root, 7, ref)
	defer snapshot_release(&hidden)
	testing.expect_value(t, absent, Error.Not_Found)
	testing.expect(t, create_handoff(root, 7, ref, commit.topic, "reuse", 100) != .None)
	prior, pe := receipt(root, CONTROL_ASK)
	defer receipt_release(&prior)
	testing.expect_value(t, pe, Error.None)
	testing.expect_value(t, prior.status, rs.Receipt_Status.Done)
	expired, ee := receipt(root, CONTROL_RETRY)
	defer receipt_release(&expired)
	testing.expect_value(t, ee, Error.None)
	testing.expect_value(t, expired.status, rs.Receipt_Status.Failed)
}

@(test)
control_v1_reads_and_upgrade_rollback :: proc(t: ^testing.T) {
	root := control_folder(t)
	defer delete(root)
	defer os.remove_all(root)
	ref := control_ref(CONTROL_THREAD)
	if !testing.expect_value(t, create_handoff(root, 7, ref, "topic:ops", "first", 100), Error.None) {return}
	{
		raw, err := open_conn(root, true, false)
		if !testing.expect_value(t, err, Error.None) {return}
		defer close_conn(&raw)
		testing.expect_value(t, exec(raw.db, "DROP TABLE attempts"), Error.None)
		testing.expect_value(t, exec(raw.db, "DROP TABLE removals"), Error.None)
		testing.expect_value(t, exec(raw.db, "PRAGMA user_version=1"), Error.None)
		testing.expect_value(t, commit(&raw), Error.None)
	}
	{
		read, err := open_conn(root, false, false)
		if !testing.expect_value(t, err, Error.None) {return}
		defer close_conn(&read)
		testing.expect_value(t, read.version, i64(1))
	}
	{
		writer, err := open_conn(root, true, false)
		if !testing.expect_value(t, err, Error.None) {return}
		defer close_conn(&writer)
		testing.expect_value(t, writer.version, i64(3))
		// Close the writer before any COMMIT. No v3 table may survive.
	}
	{
		read, err := open_conn(root, false, false)
		if !testing.expect_value(t, err, Error.None) {return}
		defer close_conn(&read)
		testing.expect_value(t, read.version, i64(1))
	}
	ask := Request{id = CONTROL_ASK, owner = 7, input = CONTROL_DIGEST}
	testing.expect_value(t, begin_attempt(root, ask, ref, "topic:ops", 0, false, ""), Error.None)
	{
		read, err := open_conn(root, false, false)
		if !testing.expect_value(t, err, Error.None) {return}
		defer close_conn(&read)
		testing.expect_value(t, read.version, i64(3))
	}
}

// The pinned unix SQLite VFS exposes this version-3 table through FILE_POINTER.
// Only xSync is substituted, on one private connection during its COMMIT.
@(private = "file")
Control_IO_Methods :: struct {
	version: i32,
	close, read, write, truncate: rawptr,
	sync: proc "c" (file: rawptr, flags: i32) -> i32,
	file_size, lock, unlock, reserved, control, sector, device: rawptr,
	shm_map, shm_lock, shm_barrier, shm_unmap, fetch, unfetch: rawptr,
}

@(private = "file")
Control_SQLite_File :: struct {
	methods: ^Control_IO_Methods,
}

@(private = "file", thread_local)
sync_fault_hits: int

@(private = "file")
fail_control_sync :: proc "c" (file: rawptr, flags: i32) -> i32 {
	sync_fault_hits += 1
	return 10 | (4 << 8) // SQLITE_IOERR_FSYNC
}

@(test)
control_failed_database_sync_rolls_back :: proc(t: ^testing.T) {
	root := control_folder(t)
	defer delete(root)
	defer os.remove_all(root)
	ref := control_ref(CONTROL_THREAD)
	if !testing.expect_value(t, create_handoff(root, 7, ref, "topic:ops", "first", 100), Error.None) {return}
	q := Request{id = CONTROL_ASK, owner = 7, input = CONTROL_DIGEST}
	{
		writer, opened := open_conn(root, true, false)
		if !testing.expect_value(t, opened, Error.None) {return}
		defer close_conn(&writer)
		if !testing.expect_value(t, insert_request(&writer, q), Error.None) {return}
		file: ^Control_SQLite_File
		if !testing.expect_value(t, sqlite3_file_control(writer.db, "main", 7, &file), i32(0)) {return}
		if !testing.expect(t, file != nil && file.methods != nil && file.methods.version == 3) {return}
		original := file.methods
		replacement := original^
		replacement.sync = fail_control_sync
		sync_fault_hits = 0
		// lifetime: COMMIT invokes xSync synchronously and the original table is
		// restored before rollback, close, or the end of replacement's frame.
		file.methods = &replacement
		failure := commit(&writer)
		file.methods = original
		testing.expect_value(t, failure, Error.Io)
		testing.expect(t, sync_fault_hits > 0)
	}
	old, read_error := receipt(root, CONTROL_ASK)
	defer receipt_release(&old)
	testing.expect_value(t, read_error, Error.None)
	testing.expect_value(t, old.status, rs.Receipt_Status.Missing)
	testing.expect_value(t, begin_attempt(root, q, ref, "topic:ops", 0, false, ""), Error.None)
}

@(test)
control_partial_schema_is_never_admitted :: proc(t: ^testing.T) {
	root := control_folder(t)
	defer delete(root)
	defer os.remove_all(root)
	ref := control_ref(CONTROL_THREAD)
	if !testing.expect_value(t, create_handoff(root, 7, ref, "topic:ops", "first", 100), Error.None) {return}
	{
		raw, err := open_conn(root, true, false)
		if !testing.expect_value(t, err, Error.None) {return}
		defer close_conn(&raw)
		testing.expect_value(t, exec(raw.db, "DROP TABLE removals"), Error.None)
		testing.expect_value(t, commit(&raw), Error.None)
	}
	snapshot, refused := load(root, 7, ref)
	defer snapshot_release(&snapshot)
	testing.expect_value(t, refused, Error.Corrupt)
	q := Request{id = CONTROL_ASK, owner = 7, input = CONTROL_DIGEST}
	testing.expect_value(t, begin_attempt(root, q, ref, "topic:ops", 0, false, ""), Error.Corrupt)
}
