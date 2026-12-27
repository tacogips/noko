#+test
#+build darwin
package gcsweep_remove

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

foreign import witness_sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign witness_sqlite {
	@(private = "file")
	sqlite3_get_autocommit :: proc "c" (db: rawptr) -> i32 ---
	@(private = "file")
	sqlite3_db_readonly :: proc "c" (db: rawptr, schema: cstring) -> i32 ---
	@(private = "file")
	sqlite3_txn_state :: proc "c" (db: rawptr, schema: cstring) -> i32 ---
}

when !FAULTS {
	// Keep the imports used when the fault witnesses are disabled.
	@(private = "file")
	witness_import_anchor :: proc() {
		_ = runtime.Assertion_Failure_Proc(nil)
		_ = fmt.sbprintf
		_ = os.open
		_ = strings.Builder{}
		_ = posix.close
		_ = testing.expect
	}
}

when FAULTS {
	@(private = "file")
	Witness :: struct {
		f: Fixture,
		inputs: []string,
		out: ^strings.Builder,
		index, current: int,
		mode, verdict: string,
		original: [2][2]u64,
		competitor: i32,
		writer: ^Db, // valid between BEGIN and the end of delete_family
		preview_id: string,
		staged, touched, deleted_live, live_at_begin: bool,
		replacement: [2]u64,
		resurrected: bool,
		cut: Fault_Point,
		stopped: bool,
	}
	@(private = "file")
	witness: ^Witness // lifetime: synchronous run_witness, one test thread

	@(private = "file")
	witness_assertion: runtime.Assertion_Failure_Proc

	// The test runner can abandon a failing test without unwinding its stack.
	// Clear replay hooks before it can dispatch the next test.
	@(private = "file")
	witness_failure :: proc(prefix, message: string, loc: runtime.Source_Code_Location) -> ! {
		if witness != nil && witness.competitor >= 0 {
			_ = posix.close(posix.FD(witness.competitor))
		}
		witness = nil
		fault_hook, witness_begin_observer, witness_preview_observer = nil, nil, nil
		failure := witness_assertion
		witness_assertion = nil
		if failure != nil {failure(prefix, message, loc)}
		runtime.default_assertion_failure_proc(prefix, message, loc)
	}

	@(private = "file")
	@(rodata)
	witness_ids := [2]string{"old", "young"}

	@(private = "file")
	witness_next :: proc() -> string {
		if witness.index == len(witness.inputs) {return ""}
		fields, err := strings.split(witness.inputs[witness.index], " ", context.temp_allocator)
		assert(err == nil && len(fields) == 5)
		return fields[2]
	}

	@(private = "file")
	probe_path :: proc(path: string) -> bool {
		st: posix.stat_t
		if posix.lstat(c_path(path), &st) == .OK {return true}
		assert(gcrm_errno()^ == ENOENT)
		return false
	}

	@(private = "file")
	probe_lock :: proc(f: Fixture, id: string) -> bool {
		name := c_path(fmt.tprintf("%s/.noko/session-locks/%s.lock", f.sessions, id))
		fd := i32(posix.open(name, {.RDWR, .NOFOLLOW, .CLOEXEC}))
		if fd < 0 {
			assert(gcrm_errno()^ == ENOENT)
			return false
		}
		busy := gcrm_flock(fd, LOCK_EX_NB) != 0
		if busy {assert(gcrm_errno()^ == EWOULDBLOCK)}
		assert(posix.close(posix.FD(fd)) == .OK)
		return busy
	}

	@(private = "file")
	probe_writer :: proc(expect_busy: bool) {
		db: Db
		db.allocator = context.temp_allocator
		assert(db_open(&db, witness.f.database, OPEN_READWRITE))
		assert(sqlite3_busy_timeout(db.handle, 0) == 0)
		began := run(&db, "BEGIN IMMEDIATE")
		if expect_busy {
			assert(!began && db.code == 5)
		} else {
			assert(began && run(&db, "ROLLBACK"))
		}
		assert(sqlite3_close(db.handle) == 0)
	}

	@(private = "file")
	checked_bytes :: proc(path: string) -> string {
		file, opened := os.open(path, os.O_RDONLY)
		assert(opened == nil)
		bytes, read := os.read_entire_file(file, context.temp_allocator)
		closed := os.close(file)
		assert(read == nil && closed == nil)
		return string(bytes)
	}

	@(private = "file")
	family_observation :: proc(fam: int, db: ^Db, fenced: bool) -> [13]bool {
		x := witness
		id := witness_ids[fam]
		row, row_ok := one_integer(db, "SELECT count(*) FROM workflow_runtime_snapshots WHERE session_id=?1", {id})
		claim, claim_ok := one_integer(db, "SELECT count(*) FROM workflow_session_claims WHERE session_id=?1 AND phase='active'", {id})
		assert(row_ok && claim_ok && row <= 1 && claim <= 1)
		tombstone, pending := false, false
		if fenced {
			n, found := one_integer(db, "SELECT count(*) FROM session_retention_tombstones WHERE session_id=?1", {id})
			p, pending_ok := one_integer(db, "SELECT count(*) FROM session_retention_tombstones WHERE session_id=?1 AND cleanup_pending=1 AND artifact_root=?2", {id, x.f.artifacts})
			assert(found && pending_ok && n <= 1 && p <= 1)
			tombstone, pending = n == 1, p == 1
		}
		path := fmt.tprintf("%s/%s", x.f.artifacts, id)
		aside := fmt.tprintf("%s/original", x.f.root)
		at_name := probe_path(path)
		swapped := at_name && identity(path) != x.original[fam]
		if swapped {
			assert(fam == 0 && identity(path) == x.replacement)
			path = aside
		}
		artifact := probe_path(path)
		if artifact {assert(identity(path) == x.original[fam])}
		marker_path := fmt.tprintf("%s/%s", path, MARKER_NAME)
		marked := artifact && probe_path(marker_path)
		if marked {assert(checked_bytes(marker_path) == marker(id, x.f.sessions))}
		record_path := fmt.tprintf("%s/.noko-cleanup.%s", x.f.artifacts, id)
		record := probe_path(record_path)
		valid := false
		if record {
			assert(fam == 0)
			valid = checked_bytes(record_path) == expected_record(x.f.artifacts, x.original[fam], x.f.sessions)
		}
		if fam == 0 && artifact && record && valid && !probe_path(fmt.tprintf("%s/result", path)) {
			x.staged = true
		}
		lost_other := false
		if fam == 0 && x.replacement != {} {
			sentinel := fmt.tprintf("%s/sentinel", x.f.root)
			if swapped {sentinel = fmt.tprintf("%s/%s", x.f.artifacts, id)}
			lost_other = !probe_path(sentinel)
			if !lost_other {
				assert(identity(sentinel) == x.replacement)
				assert(checked_bytes(fmt.tprintf("%s/kept", sentinel)) == "untouched replacement")
			}
		}
		held := fam == 0 && x.competitor >= 0 && probe_lock(x.f, id)
		return {row == 1, claim == 1 || held, held, tombstone, pending, artifact,
			fam == 0 && x.resurrected, marked, fam == 0 && x.staged, record, valid, swapped, lost_other}
	}

	@(private = "file")
	emit_witness :: proc(action: string, target: int, phase: string, verdict: string = "") {
		x := witness
		assert(x.index < len(x.inputs))
		row := x.inputs[x.index]
		name := row[:strings.index_byte(row, ' ')]
		input_mode := x.mode if action == "init" else "-"
		assert(row == fmt.tprintf("%s %d %s %d %s", name, x.index, action, target, input_mode))
		if verdict != "" {x.verdict = verdict}
		db: Db
		db.allocator = context.temp_allocator
		assert(db_open(&db, x.f.database, OPEN_READWRITE))
		table, table_ok := one_integer(&db, "SELECT count(*) FROM sqlite_master WHERE name='session_retention_tombstones'")
		assert(table_ok && table <= 1)
		families: [2][13]bool
		for i in 0 ..< len(families) {families[i] = family_observation(i, &db, table == 1)}
		assert(sqlite3_close(db.handle) == 0)
		x.touched = x.touched || families[0][3] || families[0][8]
		x.deleted_live = x.deleted_live || (families[0][3] && x.live_at_begin)
		fmt.sbprintf(x.out, "%s\t%d\t%s\t%d\t%s\t%s\t%d\t%s\t%d\t%d",
			name, x.index, action, target, x.mode, phase, x.current, x.verdict,
			int(x.touched), int(x.deleted_live))
		for family in families {
			strings.write_byte(x.out, '\t')
			for flag in family {strings.write_byte(x.out, '1' if flag else '0')}
		}
		strings.write_byte(x.out, '\n')
		x.index += 1
	}

	@(private = "file")
	witness_begin :: proc(db: ^Db) {
		x := witness
		assert(sqlite3_get_autocommit(db.handle) == 0 && probe_lock(x.f, "old"))
		assert(!probe_lock(x.f, "young"))
		probe_writer(true)
		x.writer = db
		x.live_at_begin = count(x.f, "SELECT count(*) FROM workflow_session_claims WHERE session_id='old' AND phase='active'") == 1
		emit_witness("begin", -1, "inTx")
	}

	@(private = "file")
	witness_preview :: proc(db: ^Db, id: string) {
		// Preview holds a read snapshot. Only apply may enter a write transaction.
		assert(sqlite3_db_readonly(db.handle, "main") == 1 && sqlite3_txn_state(db.handle, "main") != 2)
		assert(!probe_lock(witness.f, id))
		assert(witness.preview_id == "" && id == "old")
		witness.preview_id = "old"
	}

	@(private = "file")
	write_retired_witness :: proc() {
		db: Db
		db.allocator = context.temp_allocator
		assert(db_open(&db, witness.f.database, OPEN_READWRITE))
		inserted := run(&db, "INSERT INTO workflow_runtime_snapshots VALUES ('old','old',NULL,?1)",
			{header("old", "old", "", "completed", OLD_TIME)})
		if !inserted {assert(string(sqlite3_errmsg(db.handle)) == "session payloads expired under terminal retention")}
		assert(sqlite3_close(db.handle) == 0)
		witness.resurrected = stored(witness.f, "old") == 1
		emit_witness("writeRetired", 0, "committed", "resurrected" if inserted else "refused")
	}

	@(private = "file")
	witness_fault :: proc(point: Fault_Point, id: string) -> bool {
		x := witness
		#partial switch point {
		case .Before_Locks:
			assert(id == "old" && !probe_lock(x.f, id) && !probe_lock(x.f, "young"))
			x.current = 0
			emit_witness("plan", 0, "planned", "planned")
			if witness_next() == "competitorStart" {
				name := fmt.tprintf("%s/.noko/session-locks/old.lock", x.f.sessions)
				fd := i32(posix.open(c_path(name), {.CREAT, .RDWR, .NOFOLLOW, .CLOEXEC}, file_mode(0o600)))
				assert(fd >= 0 && gcrm_flock(fd, LOCK_EX_NB) == 0)
				x.competitor = fd
				emit_witness("competitorStart", 0, "planned")
			}
		case .Before_Begin:
			assert(id == "old" && probe_lock(x.f, id) && !probe_lock(x.f, "young"))
			probe_writer(false)
			emit_witness("lock", -1, "locked", "locked")
			if witness_next() == "competitorClaim" {
				execute(x.f, "INSERT INTO workflow_session_claims VALUES ('old','1','competitor','active',NULL)")
				emit_witness("competitorClaim", 0, "locked")
			}
		case .Before_Commit:
			if witness_next() == "crash" {
				assert(x.writer != nil && sqlite3_get_autocommit(x.writer.handle) == 0)
				row, read := one_integer(x.writer, "SELECT count(*) FROM workflow_runtime_snapshots WHERE session_id='old'")
				assert(read && row == 0 && stored(x.f, "old") == 1)
				x.cut, x.stopped = point, true
				return false
			}
		case .After_Commit:
			assert(id == "old" && x.writer != nil && sqlite3_get_autocommit(x.writer.handle) != 0)
			assert(probe_lock(x.f, id) && !probe_lock(x.f, "young"))
			x.writer = nil
			emit_witness("commit", -1, "committed", "committed")
			next := witness_next()
			if next == "writeRetired" {
				write_retired_witness()
				return false
			}
			if next == "crash" {
				x.cut, x.stopped = point, true
				return false
			}
			if next == "" {return false}
		case .Before_Marker:
			assert(id == "old" && probe_lock(x.f, id))
			emit_witness("stage", 0, "committed")
		case .Before_Rmdir:
			assert(id == "old" && probe_lock(x.f, id))
			if witness_next() == "loseMarker" {
				emit_witness("loseMarker", 0, "committed")
				if witness_next() == "crash" {
					x.cut, x.stopped = point, true
					return false
				}
			}
		case .Before_Forget:
			assert(id == "old" && probe_lock(x.f, id))
			if witness_next() == "removeArtifact" {
				phase := "idle" if x.cut == .Before_Rmdir else "committed"
				emit_witness("removeArtifact", 0, phase)
			}
			if witness_next() == "failForget" {return false}
		case .Before_Skip:
			if x.stopped && x.cut == .Before_Rmdir {return false}
		}
		return true
	}

	@(private = "file")
	run_witness :: proc(inputs: []string, output: ^strings.Builder) {
		f := fixture()
		add_session(f, "old", "old", "", "completed", OLD_TIME)
		add_session(f, "young", "young", "", "completed", FRESH_TIME)
		make_directory(fmt.tprintf("%s/.noko", f.sessions))
		make_directory(fmt.tprintf("%s/.noko/session-locks", f.sessions))
		mode := "preview" if strings.has_suffix(inputs[0], " preview") else "apply"
		x := Witness{f = f, inputs = inputs, mode = mode, out = output, competitor = -1}
		for id, i in witness_ids {
			path := fmt.tprintf("%s/%s", f.artifacts, id)
			make_directory(path)
			write_file(fmt.tprintf("%s/%s", path, MARKER_NAME), marker(id, f.sessions))
			write_file(fmt.tprintf("%s/result", path), id)
			x.original[i] = identity(path)
		}
		witness = &x
		defer {
			witness = nil
			if x.competitor >= 0 {assert(posix.close(posix.FD(x.competitor)) == .OK)}
		}
		emit_witness("init", -1, "idle", "none")
		r := custom(f)
		fault_hook, witness_begin_observer, witness_preview_observer = witness_fault, witness_begin, witness_preview
		defer fault_hook, witness_begin_observer, witness_preview_observer = nil, nil, nil
		before_db, before_tree := dump(f), artifact_snapshot(f)
		if mode == "preview" {r.mode = .Preview}
		out := apply(r)
		x.writer = nil
		if mode == "preview" {
			assert(out.state == .Done && out.results.totals.selected_count == 1 && x.preview_id == "old")
			assert(out.results.totals.selected_bytes == u64(len(header("old", "old", "", "completed", OLD_TIME))))
			assert(dump(f) == before_db && artifact_snapshot(f) == before_tree)
			assert(!probe_lock(f, "old") && !probe_lock(f, "young"))
			probe_writer(false)
			emit_witness("plan", 0, "idle", "reported")
		}
		switch witness_next() {
		case "lock":
			assert(out.state == .Done && out.results.locked == 1)
			assert(reason_of(out.results.families, "old") == .Execution_Locked)
			assert(dump(f) == before_db && artifact_snapshot(f) == before_tree)
			probe_writer(false)
			emit_witness("lock", -1, "idle", "busy")
		case "commit":
			assert(out.state == .Done && out.results.changed == 1)
			assert(reason_of(out.results.families, "old") == .Changed_During_Admission)
			assert(!probe_lock(f, "old") && artifact_snapshot(f) == before_tree)
			probe_writer(false)
			emit_witness("commit", -1, "idle", "changed")
		case "crash":
			assert(x.stopped && out.state == .Failed && !probe_lock(f, "old") && !probe_lock(f, "young"))
			probe_writer(false)
			if x.cut == .Before_Commit {
				assert(dump(f) == before_db && artifact_snapshot(f) == before_tree)
			} else {
				assert(x.cut == .After_Commit || x.cut == .Before_Rmdir)
				assert(out.results.removed_count == 1)
			}
			emit_witness("crash", -1, "idle", "crashed")
		}
		if witness_next() == "replaceDirectory" {
			assert(x.cut == .Before_Rmdir)
			path := tree_of(f)
			original, sentinel := fmt.tprintf("%s/original", f.root), fmt.tprintf("%s/sentinel", f.root)
			assert(posix.rename(c_path(path), c_path(original)) == 0)
			make_directory(path)
			write_file(fmt.tprintf("%s/kept", path), "untouched replacement")
			x.replacement = identity(path)
			emit_witness("replaceDirectory", 0, "idle")
			assert(posix.rename(c_path(path), c_path(sentinel)) == 0)
			assert(posix.rename(c_path(original), c_path(path)) == 0)
			emit_witness("restoreDirectory", 0, "idle")
			x.stopped = false
			out = apply(r)
			assert(out.state == .Done && !probe_lock(f, "old"))
			assert(skipped_reason(out.skipped, path) == INCOMPLETE)
			emit_witness("failForget", 0, "idle", "incomplete")
			out = apply(r)
		}
		if witness_next() == "finish" {
			assert(out.state == .Done && !probe_lock(f, "old") && !probe_lock(f, "young"))
			emit_witness("finish", 0, "idle", "finished")
		}
		assert(x.index == len(inputs))
	}

	@(private)
	replay_deletion_witnesses :: proc(t: ^testing.T) {
		if string(posix.getenv("GCDELETE_REPLAY")) != "1" {return}
		witness_assertion = context.assertion_failure_proc
		context.assertion_failure_proc = witness_failure
		defer witness_assertion = nil
		data := checked_bytes("witness-input.txt")
		lines, err := strings.split(data, "\n", context.temp_allocator)
		assert(err == nil && len(lines) == 53 && lines[0] == "gc-delete-replay-1" && lines[52] == "")
		output := strings.builder_make(context.temp_allocator)
		start := 1
		for i in 2 ..= 52 {
			if i != 52 && !strings.contains(lines[i], " 0 init ") {continue}
			run_witness(lines[start:i], &output)
			start = i
		}
		// The comparator runs only when the complete observation file closed.
		fd := posix.open("witness-native.txt", {.WRONLY, .CREAT, .EXCL, .CLOEXEC}, file_mode(0o600))
		assert(fd >= 0)
		text := strings.to_string(output)
		done := 0
		for done < len(text) {
			n := posix.write(fd, raw_data(text[done:]), uint(len(text)) - uint(done))
			if n < 0 && gcrm_errno()^ == EINTR {continue}
			if n <= 0 {break}
			done += int(n)
		}
		closed := posix.close(fd)
		testing.expect(t, done == len(text) && closed == .OK, "native witness observation file")
	}
}
