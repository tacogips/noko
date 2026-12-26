#+test
#+build darwin
package gcsweep_remove

// Artifact directories and log files. The fixture and fault helpers are in
// store_darwin_test.odin.

import gs ".."
import gsl "../local"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private = "file")
write_file :: proc(path: string, data: string) {
	fd := posix.open(c_path(path), {.WRONLY, .CREAT, .EXCL}, file_mode(0o600))
	assert(fd >= 0)
	defer posix.close(fd)
	if len(data) > 0 {
		assert(posix.write(fd, raw_data(data), uint(len(data))) == len(data))
	}
}

@(private = "file")
contents :: proc(path: string) -> (string, u64) {
	fd := posix.open(c_path(path), {})
	assert(fd >= 0)
	defer posix.close(fd)
	s: posix.stat_t
	assert(posix.fstat(fd, &s) == .OK)
	data := make([]u8, int(s.st_size), context.temp_allocator)
	assert(int(posix.read(fd, raw_data(data), uint(len(data)))) == len(data))
	return string(data), u64(s.st_nlink)
}

@(private = "file")
marker :: proc(id, store: string) -> string {
	return strings.concatenate({`{"version":1,"sessionId":"`, id, `","sessionStore":"`, store, `"}`}, context.temp_allocator)
}

@(private = "file")
skipped_reason :: proc(skipped: []gs.Skipped_Artifact, path: string) -> string {
	for item in skipped {
		if item.path == path {return item.reason}
	}
	return ""
}

@(test)
artifact_ownership_decides :: proc(t: ^testing.T) {
	f := fixture()
	ids := [?]string{"own", "foreign", "bad", "big", "bare"}
	for id in ids {
		add_session(f, id, id, "", "completed", OLD_TIME)
		make_directory(fmt.tprintf("%s/%s", f.artifacts, id))
		write_file(fmt.tprintf("%s/%s/result", f.artifacts, id), "data")
	}
	marker_of :: proc(f: Fixture, id: string) -> string {
		return fmt.tprintf("%s/%s/%s", f.artifacts, id, MARKER_NAME)
	}
	write_file(marker_of(f, "own"), marker("own", f.sessions))
	write_file(marker_of(f, "foreign"), marker("foreign", "/somewhere/else"))
	write_file(marker_of(f, "bad"), "{")
	large := make([]u8, MAX_MARKER_BYTES + 1, context.temp_allocator)
	for &b in large {b = ' '}
	write_file(marker_of(f, "big"), string(large))

	// Outside the default layout an unmarked directory belongs to nobody.
	r := request(f)
	r.default_layout = false
	out := apply(r)
	testing.expect_value(t, out.state, gs.Store_State.Done)
	testing.expect_value(t, out.results.removed_count, u64(5))
	testing.expect_value(t, out.results.pending, u64(4))
	testing.expect_value(t, len(out.skipped), 4)
	want := [?][2]string {
		{"bad", "artifactOwnerUnreadable"},
		{"bare", "artifactRootNotBoundToStore"},
		{"big", "artifactOwnerUnreadable"},
		{"foreign", "artifactOwnedByAnotherStore"},
	}
	for w, i in want {
		path := fmt.tprintf("%s/%s", f.artifacts, w[0])
		testing.expectf(t, skipped_reason(out.skipped, path) == w[1], "%s: %v", w[0], out.skipped)
		if i < len(out.skipped) {testing.expect_value(t, out.skipped[i].session, w[0])}
		testing.expectf(t, exists(fmt.tprintf("%s/result", path)), "%s: content removed", w[0])
	}
	testing.expect(t, !exists(fmt.tprintf("%s/own", f.artifacts)))

	// In the default layout the unmarked one is the store's own.
	again := apply(request(f))
	testing.expect_value(t, again.state, gs.Store_State.Done)
	testing.expect_value(t, again.results.pending, u64(3))
	testing.expect(t, !exists(fmt.tprintf("%s/bare", f.artifacts)))
	for id in ([3]string{"bad", "big", "foreign"}) {
		testing.expectf(t, exists(fmt.tprintf("%s/%s/result", f.artifacts, id)), "%s: content removed", id)
	}
}

@(test)
artifact_removal_never_leaves_its_tree :: proc(t: ^testing.T) {
	f := fixture()
	add_session(f, "old", "old", "", "completed", OLD_TIME)
	outside := fmt.tprintf("%s/outside", f.root)
	make_directory(outside)
	make_directory(fmt.tprintf("%s/dir", outside))
	write_file(fmt.tprintf("%s/keep", outside), "keep me")
	write_file(fmt.tprintf("%s/dir/leaf", outside), "and me")

	tree := fmt.tprintf("%s/old", f.artifacts)
	make_directory(tree)
	write_file(fmt.tprintf("%s/%s", tree, MARKER_NAME), marker("old", f.sessions))
	make_directory(fmt.tprintf("%s/a", tree))
	make_directory(fmt.tprintf("%s/a/b", tree))
	make_directory(fmt.tprintf("%s/a/b/c", tree))
	write_file(fmt.tprintf("%s/a/b/c/deep", tree), "deep")
	// A marker name below the top level is an ordinary file.
	write_file(fmt.tprintf("%s/a/%s", tree, MARKER_NAME), "{}")
	assert(posix.symlink(c_path(fmt.tprintf("%s/keep", outside)), c_path(fmt.tprintf("%s/file-link", tree))) == .OK)
	assert(posix.symlink(c_path(outside), c_path(fmt.tprintf("%s/a/directory-link", tree))) == .OK)
	sealed := fmt.tprintf("%s/sealed", tree)
	make_directory(sealed)
	write_file(fmt.tprintf("%s/inside", sealed), "x")
	assert(posix.chmod(c_path(sealed), file_mode(0o500)) == .OK)

	out := apply(request(f))
	testing.expect_value(t, out.state, gs.Store_State.Done)
	testing.expect_value(t, out.results.pending, u64(0))
	testing.expect_value(t, len(out.skipped), 0)
	testing.expect(t, !exists(tree))
	testing.expect(t, exists(f.artifacts))
	keep, keep_links := contents(fmt.tprintf("%s/keep", outside))
	leaf, leaf_links := contents(fmt.tprintf("%s/dir/leaf", outside))
	testing.expect_value(t, keep, "keep me")
	testing.expect_value(t, leaf, "and me")
	testing.expect_value(t, keep_links, u64(1))
	testing.expect_value(t, leaf_links, u64(1))
}

// Set the modification time `days` before now.
@(private = "file")
age_file :: proc(path: string, days: int) {
	fd := posix.open(c_path(path), {.WRONLY})
	assert(fd >= 0)
	defer posix.close(fd)
	seconds := time.to_unix_seconds(time.now()) - i64(days) * 86400
	at := posix.timespec{tv_sec = posix.time_t(seconds)}
	times := [2]posix.timespec{at, at}
	assert(posix.futimens(fd, &times) == .OK)
}

// Three logs: 7 bytes 40 days old, 11 bytes 2 days old and 13 new bytes.
@(private = "file")
log_fixture :: proc() -> Fixture {
	f := fixture()
	make_directory(fmt.tprintf("%s/.noko", f.root))
	make_directory(fmt.tprintf("%s/.noko/logs", f.root))
	write_file(log_path(f, "a.log"), "0123456")
	write_file(log_path(f, "b.log"), "0123456789A")
	write_file(log_path(f, "c.log"), "0123456789ABC")
	age_file(log_path(f, "a.log"), 40)
	age_file(log_path(f, "b.log"), 2)
	return f
}

@(private = "file")
log_path :: proc(f: Fixture, name: string) -> string {
	return fmt.tprintf("%s/.noko/logs/%s", f.root, name)
}

// List the logs, then remove what 30 days select.
@(private = "file")
sweep_logs :: proc(t: ^testing.T, f: Fixture, mode: gs.Mode) -> gs.Log_Removal {
	o: gsl.Observation
	gsl.observation_init(&o, context.temp_allocator)
	parts := [2]string{".noko", "logs"}
	testing.expect_value(t, gsl.observe_logs(&o, f.root, parts[:]), gs.Logs_State.Listed)
	removal, ok := remove_logs(
		{
			base = f.root,
			parts = parts[:],
			kind = .User,
			entries = o.entries[:],
			limits = {has_age = true, age_days = 30},
			now_ns = i128(time.to_unix_nanoseconds(time.now())),
			mode = mode,
		},
		context.temp_allocator,
	)
	testing.expect(t, ok)
	return removal
}

@(test)
logs_are_removed_only_when_unchanged :: proc(t: ^testing.T) {
	f := log_fixture()
	write_file(fmt.tprintf("%s/target", f.root), "linked")
	assert(posix.symlink("../../target", c_path(log_path(f, "d.log"))) == .OK)
	preview := sweep_logs(t, f, .Preview)
	testing.expect_value(t, preview, gs.Log_Removal{})
	testing.expect(t, exists(log_path(f, "a.log")))

	removal := sweep_logs(t, f, .Apply)
	testing.expect_value(t, removal, gs.Log_Removal{count = 1, bytes = 7})
	testing.expect(t, !exists(log_path(f, "a.log")))
	for name in ([3]string{"b.log", "c.log", "d.log"}) {
		testing.expectf(t, exists(log_path(f, name)), "%s was removed", name)
	}
	target, _ := contents(fmt.tprintf("%s/target", f.root))
	testing.expect_value(t, target, "linked")

	when !FAULTS {
		testing.fail_now(t, "build the deletion tests with GCDELETE_FAULTS")
	} else {
		changes := [?]proc(f: Fixture) {
			proc(f: Fixture) {
				fd := posix.open(c_path(log_path(f, "a.log")), {.WRONLY, .APPEND})
				assert(fd >= 0)
				one := "x"
				assert(posix.write(fd, raw_data(one), 1) == 1)
				posix.close(fd)
			},
			proc(f: Fixture) {
				assert(posix.unlink(c_path(log_path(f, "a.log"))) == .OK)
				write_file(log_path(f, "a.log"), "0123456")
			},
			proc(f: Fixture) {
				assert(posix.link(c_path(log_path(f, "a.log")), c_path(fmt.tprintf("%s/second", f.root))) == .OK)
			},
		}
		fault_hook = inject
		defer fault_hook = nil
		for act, i in changes {
			g := log_fixture()
			armed = {point = .Before_Unlink, fixture = g, act = act}
			got := sweep_logs(t, g, .Apply)
			testing.expectf(t, armed.ran == 1 && armed.act == nil, "change %d did not run", i)
			testing.expectf(t, got == gs.Log_Removal{changed = 1}, "change %d gave %v", i, got)
			testing.expectf(t, exists(log_path(g, "a.log")), "change %d: removed", i)
		}

		// Another process writes it and holds its lock.
		fault_hook = nil
		g := log_fixture()
		held := i32(posix.open(c_path(log_path(g, "a.log")), {}))
		assert(held >= 0)
		defer gsl.close_fd(held)
		assert(gcrm_flock(held, LOCK_EX_NB) == 0)
		got := sweep_logs(t, g, .Apply)
		testing.expect_value(t, got, gs.Log_Removal{locked = 1})
		testing.expect(t, exists(log_path(g, "a.log")))
	}
}

when FAULTS {
	// One expired session in a custom root, with its marked directory unless
	// `bare_root`.
	@(private = "file")
	lone :: proc(bare_root := false) -> Fixture {
		f := fixture()
		add_session(f, "old", "old", "", "completed", OLD_TIME)
		if !bare_root {
			make_directory(tree_of(f))
			write_file(fmt.tprintf("%s/%s", tree_of(f), MARKER_NAME), marker("old", f.sessions))
			write_file(fmt.tprintf("%s/result", tree_of(f)), "data")
		}
		return f
	}

	// A queue that holds an id which is not TEXT is refused before any removal:
	// neither the expired session nor an earlier pending tree may change.
	a_non_text_pending_id_stops_before_cleanup :: proc(t: ^testing.T, blob: bool) {
		f := lone()
		execute(f, CREATE_TOMBSTONES)
		execute(f, CREATE_MESSAGE_TOMBSTONES)
		rows := i64(1)
		owned := [2]string{tree_of(f), fmt.tprintf("%s/p00000", f.artifacts)}
		trees := owned[:1]
		if blob {
			// A full page of well-formed ids sorts before the BLOB.
			execute(
				f,
				"INSERT INTO session_retention_tombstones WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM n WHERE i+1<?1) SELECT printf('p%05d',i),'wf','p','t',?2,'',7,1 FROM n",
				{i64(PENDING_PAGE), f.artifacts},
			)
			execute(f, "INSERT INTO session_retention_tombstones VALUES (X'7A','wf','p','t',?1,'',7,1)", {f.artifacts})
			rows = PENDING_PAGE + 1
			make_directory(owned[1])
			write_file(fmt.tprintf("%s/%s", owned[1], MARKER_NAME), marker("p00000", f.sessions))
			write_file(fmt.tprintf("%s/result", owned[1]), "queued")
			trees = owned[:]
		} else {
			execute(f, "INSERT INTO session_retention_tombstones VALUES (NULL,'wf','p','t',?1,'',7,1)", {f.artifacts})
		}
		PENDING_ROWS :: "SELECT count(*) FROM session_retention_tombstones WHERE cleanup_pending=1 AND artifact_root=?1"
		PENDING_BYTES :: "SELECT coalesce(sum(payload_bytes),0) FROM session_retention_tombstones WHERE cleanup_pending=1 AND artifact_root=?1"
		foreign_row: cstring = "SELECT count(*) FROM session_retention_tombstones WHERE cleanup_pending=1 AND typeof(session_id)='blob'" if blob else "SELECT count(*) FROM session_retention_tombstones WHERE cleanup_pending=1 AND typeof(session_id)='null'"
		testing.expect_value(t, count(f, foreign_row), i64(1))
		testing.expect_value(t, count(f, PENDING_ROWS, {f.artifacts}), rows)
		testing.expect_value(t, count(f, PENDING_BYTES, {f.artifacts}), rows * 7)

		rows_before := dump(f)
		markers, results: [2]string
		for tree, i in trees {
			markers[i], _ = contents(fmt.tprintf("%s/%s", tree, MARKER_NAME))
			results[i], _ = contents(fmt.tprintf("%s/result", tree))
		}
		preview := custom(f)
		preview.mode = .Preview
		for r in ([2]Store_Request{preview, custom(f)}) {
			out := apply(r)
			testing.expectf(t, out.state == .Failed, "blob=%v %v: %v", blob, r.mode, out.state)
			testing.expect(t, !out.results.examined)
			testing.expect_value(t, out.results.removed_count, u64(0))
			testing.expect_value(t, out.results.removed_bytes, u64(0))
			testing.expect_value(t, dump(f), rows_before)
			testing.expect_value(t, stored(f, "old"), i64(1))
			testing.expect_value(t, count(f, PENDING_ROWS, {f.artifacts}), rows)
			testing.expect_value(t, count(f, PENDING_BYTES, {f.artifacts}), rows * 7)
			for tree, i in trees {
				marker_path, result_path := fmt.tprintf("%s/%s", tree, MARKER_NAME), fmt.tprintf("%s/result", tree)
				if !testing.expectf(t, exists(marker_path) && exists(result_path), "blob=%v: %s changed", blob, tree) {continue}
				marker_now, _ := contents(marker_path)
				result_now, _ := contents(result_path)
				testing.expect_value(t, marker_now, markers[i])
				testing.expect_value(t, result_now, results[i])
			}
		}
	}

	// Only pending ids of the selected root are validated: a finished row with a
	// foreign id and another root's queue do not stop a run.
	other_rows_do_not_stop_a_pending_walk :: proc(t: ^testing.T) {
		f := lone()
		execute(f, CREATE_TOMBSTONES)
		execute(f, CREATE_MESSAGE_TOMBSTONES)
		elsewhere := fmt.tprintf("%s/elsewhere", f.root)
		execute(f, "INSERT INTO session_retention_tombstones VALUES (NULL,'wf','p','t',?1,'',0,0)", {f.artifacts})
		execute(f, "INSERT INTO session_retention_tombstones VALUES (X'7A','wf','p','t',?1,'',0,0)", {f.artifacts})
		execute(f, "INSERT INTO session_retention_tombstones VALUES ('queued','wf','p','t',?1,'',7,1)", {f.artifacts})
		execute(f, "INSERT INTO session_retention_tombstones VALUES ('other','wf','p','t',?1,'',7,1)", {elsewhere})
		out := apply(custom(f))
		testing.expect_value(t, out.state, gs.Store_State.Done)
		testing.expect_value(t, out.results.removed_count, u64(1))
		testing.expect_value(t, out.results.pending, u64(1))
		testing.expect_value(t, count(f, "SELECT count(*) FROM session_retention_tombstones WHERE session_id='queued' AND cleanup_pending=0"), i64(1))

		// The final listing of a run still reads every root, so the walk itself
		// is asked about foreign ids of another root.
		execute(f, "INSERT INTO session_retention_tombstones VALUES (NULL,'wf','p','t',?1,'',7,1)", {elsewhere})
		execute(f, "INSERT INTO session_retention_tombstones VALUES (X'7B','wf','p','t',?1,'',7,1)", {elsewhere})
		execute(f, "INSERT INTO session_retention_tombstones VALUES ('again','wf','p','t',?1,'',7,1)", {f.artifacts})
		spent, walked := preview_walk(t, f, custom(f))
		testing.expect(t, walked)
		testing.expect_value(t, spent, 1)
	}

	@(private = "file")
	tree_of :: proc(f: Fixture) -> string {return fmt.tprintf("%s/old", f.artifacts)}

	@(private = "file")
	record_of :: proc(f: Fixture) -> string {return fmt.tprintf("%s/.noko-cleanup.old", f.artifacts)}

	@(private = "file")
	custom :: proc(f: Fixture) -> Store_Request {
		r := request(f)
		r.default_layout = false
		return r
	}

	@(private = "file")
	identity :: proc(path: string) -> [2]u64 {
		s: posix.stat_t
		assert(posix.lstat(c_path(path), &s) == .OK)
		return {u64(u32(s.st_dev)), u64(s.st_ino)}
	}

	// The documented record, written here and not by the code under test.
	@(private = "file")
	expected_record :: proc(root: string, directory: [2]u64, store: string) -> string {
		at := identity(root)
		return fmt.tprintf("noko-cleanup 2\n%d %d\n%d %d\nold\n%s", at[0], at[1], directory[0], directory[1], store)
	}

	// The charge of a pending cleanup, -1 once nothing is pending.
	@(private = "file")
	charge :: proc(f: Fixture) -> i64 {
		return count(f, "SELECT coalesce((SELECT payload_bytes FROM session_retention_tombstones WHERE session_id='old' AND cleanup_pending=1), -1)")
	}

	// A session without payload rows is charged its stored header.
	@(private = "file")
	header_bytes :: proc() -> i64 {
		return i64(len(header("old", "old", "", "completed", OLD_TIME)))
	}

	@(private = "file")
	completes_once :: proc(t: ^testing.T, f: Fixture, label: string) {
		for _ in 0 ..< 2 {
			out := apply(custom(f))
			testing.expectf(t, out.state == .Done && out.results.pending == 0, "%s: %v", label, out)
			testing.expectf(t, !exists(tree_of(f)) && !exists(record_of(f)), "%s: left behind", label)
			testing.expectf(t, count(f, "SELECT count(*) FROM session_retention_tombstones WHERE session_id='old' AND cleanup_pending=0 AND payload_bytes=0") == 1, "%s: charge", label)
		}
	}

	@(private = "file")
	Occupant :: enum {
		Sentinel,
		Link,
		Hard_Link,
		Torn,
		Other_Store,
		Other_Root,
		Readable_By_Others,
	}

	// Whatever holds the record name stays as it is, and nothing is removed, with
	// the directory absent and with it marked.
	@(private = "file")
	occupied_record_names :: proc(t: ^testing.T) {
		for occupant in Occupant {
			for absent in ([2]bool{true, false}) {
				f := lone(absent)
				directory := [2]u64{1, 2} if absent else identity(tree_of(f))
				valid := expected_record(f.artifacts, directory, f.sessions)
				target := fmt.tprintf("%s/target", f.root)
				write_file(target, valid)
				switch occupant {
				case .Sentinel: write_file(record_of(f), "keep me")
				case .Link: assert(posix.symlink(c_path(target), c_path(record_of(f))) == .OK)
				// Valid bytes: only the second link refuses it.
				case .Hard_Link: assert(posix.link(c_path(target), c_path(record_of(f))) == .OK)
				case .Torn: write_file(record_of(f), valid[:len(valid) - 1])
				case .Other_Store: write_file(record_of(f), expected_record(f.artifacts, directory, "/somewhere/else"))
				case .Other_Root: write_file(record_of(f), expected_record(f.sessions, directory, f.sessions))
				case .Readable_By_Others:
					write_file(record_of(f), valid)
					assert(posix.chmod(c_path(record_of(f)), file_mode(0o644)) == .OK)
				}
				before := identity(record_of(f))
				bytes: string
				if occupant != .Link {bytes, _ = contents(record_of(f))}
				preview := custom(f)
				preview.mode = .Preview
				for r in ([3]Store_Request{preview, custom(f), custom(f)}) {
					out := apply(r)
					testing.expectf(t, out.state == .Done, "%v: %v", occupant, out)
					testing.expectf(t, skipped_reason(out.skipped, tree_of(f)) == "artifactOwnerUnreadable", "%v %v: %v", occupant, absent, out.skipped)
					testing.expectf(t, identity(record_of(f)) == before, "%v: replaced", occupant)
					testing.expectf(t, absent || exists(fmt.tprintf("%s/result", tree_of(f))), "%v: emptied", occupant)
				}
				if occupant != .Link {
					after, _ := contents(record_of(f))
					testing.expectf(t, after == bytes, "%v: changed", occupant)
				}
				kept, _ := contents(target)
				testing.expect_value(t, kept, valid)
				testing.expect_value(t, charge(f), header_bytes())
			}
		}

		// The same bytes, alone under the name, are accepted and dropped.
		f := lone(true)
		write_file(record_of(f), expected_record(f.artifacts, {1, 2}, f.sessions))
		completes_once(t, f, "a valid record of a gone directory")

		// A valid record of another directory does not let a marked one be emptied.
		g := lone()
		write_file(record_of(g), expected_record(g.artifacts, {1, 2}, g.sessions))
		out := apply(custom(g))
		testing.expect_value(t, skipped_reason(out.skipped, tree_of(g)), "artifactOwnerUnreadable")
		testing.expect(t, exists(fmt.tprintf("%s/result", tree_of(g))) && exists(record_of(g)))

		// The default layout neither reads nor removes the name.
		for absent in ([2]bool{true, false}) {
			d := lone(absent)
			write_file(record_of(d), "keep me")
			done := apply(request(d))
			testing.expect_value(t, done.results.pending, u64(0))
			testing.expect(t, !exists(tree_of(d)))
			kept, _ := contents(record_of(d))
			testing.expect_value(t, kept, "keep me")
		}
	}

	@(private = "file")
	swapped_and_interrupted_records :: proc(t: ^testing.T) {
		fault_hook = inject
		defer fault_hook = nil

		// Same bytes, another file, between the stat and the open.
		f := lone(true)
		write_file(record_of(f), expected_record(f.artifacts, {1, 2}, f.sessions))
		armed = {point = .Before_Record_Open, fixture = f, act = proc(f: Fixture) {
			other := fmt.tprintf("%s/other", f.root)
			write_file(other, expected_record(f.artifacts, {1, 2}, f.sessions))
			assert(posix.rename(c_path(other), c_path(record_of(f))) == 0)
		}}
		out := apply(custom(f))
		testing.expect(t, armed.ran >= 1 && armed.act == nil)
		testing.expect_value(t, out.results.pending, u64(1))
		testing.expect(t, exists(record_of(f)))
		testing.expect_value(t, charge(f), header_bytes())
		armed = {}
		completes_once(t, f, "swap before open")

		// Replaced after the directory went and before the unlink.
		f = lone()
		armed = {point = .Before_Forget, fixture = f, act = proc(f: Fixture) {
			assert(posix.unlink(c_path(record_of(f))) == .OK)
			write_file(record_of(f), "keep me")
		}}
		out = apply(custom(f))
		testing.expect(t, armed.ran == 1 && armed.act == nil)
		testing.expect_value(t, out.results.pending, u64(1))
		testing.expect(t, !exists(tree_of(f)))
		kept, _ := contents(record_of(f))
		testing.expect_value(t, kept, "keep me")
		testing.expect_value(t, charge(f), header_bytes())

		// Cut before the record is installed: the marker is the retry path.
		f = lone()
		armed = {point = .Before_Install, fixture = f, stop = true}
		out = apply(custom(f))
		testing.expect_value(t, armed.ran, 1)
		testing.expect_value(t, out.results.pending, u64(1))
		testing.expect(t, !exists(record_of(f)) && exists(fmt.tprintf("%s/%s", tree_of(f), MARKER_NAME)))
		testing.expect_value(t, charge(f), header_bytes())
		armed = {}
		completes_once(t, f, "cut before install")

		// The stage name is taken over between the write and the rename, by a
		// sentinel and by a copy of the exact record. Neither is moved.
		for copied in ([2]bool{false, true}) {
			g := lone()
			bytes := "keep me"
			if copied {bytes = expected_record(g.artifacts, identity(tree_of(g)), g.sessions)}
			sentinel := fmt.tprintf("%s/sentinel", g.root)
			write_file(sentinel, bytes)
			sentinel_id := identity(sentinel)
			stage := fmt.tprintf("%s/.noko-cleanup.stage", tree_of(g))
			armed = {point = .Before_Install, fixture = g, act = proc(f: Fixture) {
				stage := fmt.tprintf("%s/.noko-cleanup.stage", tree_of(f))
				assert(posix.rename(c_path(stage), c_path(fmt.tprintf("%s/real-stage", f.root))) == 0)
				assert(posix.rename(c_path(fmt.tprintf("%s/sentinel", f.root)), c_path(stage)) == 0)
			}}
			got := apply(custom(g))
			testing.expectf(t, armed.ran == 1 && armed.act == nil, "copied %v: the hook did not run", copied)
			testing.expectf(t, exists(stage) && identity(stage) == sentinel_id, "copied %v: the substitute was moved", copied)
			after, _ := contents(stage)
			testing.expect_value(t, after, bytes)
			testing.expectf(t, !exists(record_of(g)), "copied %v: a record was installed", copied)
			testing.expect(t, exists(fmt.tprintf("%s/%s", tree_of(g), MARKER_NAME)))
			testing.expect_value(t, got.results.pending, u64(1))
			testing.expect_value(t, charge(g), header_bytes())
			armed = {}
			assert(posix.rename(c_path(stage), c_path(sentinel)) == 0)
			completes_once(t, g, "swapped stage")
		}

		// Cut after rmdir, with the record still there.
		f = lone()
		armed = {point = .Before_Forget, fixture = f, stop = true}
		out = apply(custom(f))
		testing.expect_value(t, armed.ran, 1)
		testing.expect_value(t, out.results.pending, u64(1))
		testing.expect(t, !exists(tree_of(f)) && exists(record_of(f)))
		testing.expect_value(t, charge(f), header_bytes())
		armed = {}
		completes_once(t, f, "cut after rmdir")

		// The unlink of the record fails.
		f = lone()
		armed = {point = .Before_Forget, fixture = f, act = proc(f: Fixture) {
			assert(posix.chmod(c_path(f.artifacts), file_mode(0o500)) == .OK)
		}}
		out = apply(custom(f))
		assert(posix.chmod(c_path(f.artifacts), file_mode(0o700)) == .OK)
		testing.expect(t, armed.ran == 1 && armed.act == nil)
		testing.expect_value(t, out.results.pending, u64(1))
		testing.expect(t, !exists(tree_of(f)) && exists(record_of(f)))
		testing.expect_value(t, charge(f), header_bytes())
		armed = {}
		completes_once(t, f, "failed unlink")
	}

	@(private = "file")
	stage_seen: [2]u64

	@(private = "file")
	stage_of :: proc(f: Fixture) -> string {return fmt.tprintf("%s/.noko-cleanup.stage", tree_of(f))}

	// The written stage gains a link, another mode or another length before the
	// install: it is neither installed nor removed.
	@(private = "file")
	a_changed_stage_is_kept :: proc(t: ^testing.T) {
		fault_hook = inject
		defer fault_hook = nil
		changes := [?]proc(f: Fixture) {
			proc(f: Fixture) {
				stage_seen = identity(stage_of(f))
				assert(posix.link(c_path(stage_of(f)), c_path(fmt.tprintf("%s/second", f.root))) == .OK)
			},
			proc(f: Fixture) {
				stage_seen = identity(stage_of(f))
				assert(posix.chmod(c_path(stage_of(f)), file_mode(0o640)) == .OK)
			},
			proc(f: Fixture) {
				stage_seen = identity(stage_of(f))
				fd := posix.open(c_path(stage_of(f)), {.WRONLY, .APPEND})
				assert(fd >= 0)
				one := "x"
				assert(posix.write(fd, raw_data(one), 1) == 1)
				posix.close(fd)
			},
		}
		for change, i in changes {
			f := lone()
			stage_seen = {}
			armed = {point = .Before_Install, fixture = f, act = change}
			out := apply(custom(f))
			testing.expectf(t, armed.ran == 1 && armed.act == nil, "change %d did not run", i)
			testing.expectf(t, exists(stage_of(f)) && identity(stage_of(f)) == stage_seen, "change %d: the stage is gone", i)
			testing.expectf(t, !exists(record_of(f)), "change %d: installed", i)
			testing.expect(t, exists(fmt.tprintf("%s/%s", tree_of(f), MARKER_NAME)))
			testing.expect_value(t, out.results.pending, u64(1))
			testing.expect_value(t, charge(f), header_bytes())
			if i == 0 {assert(posix.unlink(c_path(fmt.tprintf("%s/second", f.root))) == .OK)}
			armed = {}
			completes_once(t, f, "changed stage")
		}
	}

	@(private = "file")
	cut_rmdir: bool
	@(private = "file")
	skip_refusals: int

	@(private = "file")
	cut_and_refuse :: proc(point: Fault_Point, name: string) -> bool {
		if point == .Before_Rmdir && cut_rmdir {return false}
		if point == .Before_Skip && skip_refusals > 0 {
			skip_refusals -= 1
			return false
		}
		return true
	}

	// A kept tree whose reason cannot be recorded fails the run, on the fresh
	// cleanup and on the resumed one. What was committed is still counted.
	@(private = "file")
	an_unrecorded_reason_fails_the_run :: proc(t: ^testing.T) {
		fault_hook = cut_and_refuse
		defer fault_hook = nil
		f := lone()
		for fresh in ([2]bool{true, false}) {
			cut_rmdir, skip_refusals = true, 1
			out := apply(custom(f))
			testing.expectf(t, skip_refusals == 0, "fresh %v: nothing was refused", fresh)
			testing.expectf(t, out.state == .Failed, "fresh %v: %v", fresh, out.state)
			testing.expect_value(t, out.results.removed_count, u64(1 if fresh else 0))
			testing.expect(t, exists(tree_of(f)) && exists(record_of(f)))
			testing.expect_value(t, charge(f), header_bytes())
		}
		g := lone()
		for h in ([2]Fixture{f, g}) {
			cut_rmdir, skip_refusals = true, 0
			out := apply(custom(h))
			testing.expect_value(t, out.state, gs.Store_State.Done)
			testing.expect_value(t, skipped_reason(out.skipped, tree_of(h)), "artifactRemovalIncomplete")
			testing.expect_value(t, out.results.pending, u64(1))
			testing.expect_value(t, charge(h), header_bytes())
		}
		cut_rmdir = false
		completes_once(t, f, "after an unrecorded reason")
		completes_once(t, g, "after a cut")
	}

	// The scripted calls of one kind: zero interrupts, a positive number shortens.
	@(private = "file")
	Script :: struct {
		kind:  Transfer,
		steps: []int,
		at:    int,
	}

	@(private = "file")
	script: Script

	@(private = "file")
	follow_script :: proc(kind: Transfer) -> (interrupted: bool, room: int) {
		if kind != script.kind || script.at >= len(script.steps) {return false, 0}
		step := script.steps[script.at]
		script.at += 1
		return step == 0, step
	}

	// Seventeen interruptions in a row refuse one transfer. Sixteen, one byte of
	// progress and sixteen more do not.
	@(private = "file")
	interrupted_transfers_are_bounded :: proc(t: ^testing.T) {
		storm: [17]int
		bearable: [33]int
		bearable[16] = 1
		defer transfer_hook = nil
		for kind in Transfer {
			for refused in ([2]bool{true, false}) {
				f := lone()
				// A record is read once the marker is gone.
				if kind == .Record_Read {
					armed = {point = .Before_Rmdir, fixture = f, stop = true}
					fault_hook = inject
					_ = apply(custom(f))
					fault_hook = nil
					testing.expect(t, exists(record_of(f)))
				}
				script = {kind, storm[:] if refused else bearable[:], 0}
				transfer_hook = follow_script
				out := apply(custom(f))
				transfer_hook = nil
				testing.expectf(t, script.at == len(script.steps), "%v %v: %d calls", kind, refused, script.at)
				testing.expectf(t, out.state == .Done, "%v %v: %v", kind, refused, out.state)
				if !refused {
					testing.expectf(t, out.results.pending == 0 && !exists(tree_of(f)) && !exists(record_of(f)), "%v: not finished", kind)
					continue
				}
				testing.expect_value(t, out.results.pending, u64(1))
				testing.expect_value(t, charge(f), header_bytes())
				switch kind {
				case .Marker_Read:
					testing.expect_value(t, skipped_reason(out.skipped, tree_of(f)), "artifactOwnerUnreadable")
					testing.expect(t, exists(fmt.tprintf("%s/result", tree_of(f))), "emptied without its marker")
				case .Record_Read:
					testing.expect_value(t, skipped_reason(out.skipped, tree_of(f)), "artifactRootNotBoundToStore")
					testing.expect(t, exists(tree_of(f)) && exists(record_of(f)))
				case .Stage_Write:
					testing.expect_value(t, skipped_reason(out.skipped, tree_of(f)), "artifactRemovalIncomplete")
					testing.expect(t, !exists(record_of(f)), "a partial record was installed")
					testing.expect(t, exists(fmt.tprintf("%s/%s", tree_of(f), MARKER_NAME)))
				}
				completes_once(t, f, "after a refused transfer")
			}
		}
	}

	// Another directory takes the name between two steps of one removal.
	@(private = "file")
	replaced_directories :: proc(t: ^testing.T) {
		fault_hook = inject
		defer fault_hook = nil
		for point in ([2]Fault_Point{.Before_Marker, .Before_Rmdir}) {
			f := lone()
			original := identity(tree_of(f))
			armed = {point = point, fixture = f, act = proc(f: Fixture) {
				assert(posix.rename(c_path(tree_of(f)), c_path(fmt.tprintf("%s/aside", f.root))) == 0)
				make_directory(tree_of(f))
			}}
			out := apply(custom(f))
			testing.expectf(t, armed.ran == 1 && armed.act == nil, "%v: the hook did not run", point)
			aside := fmt.tprintf("%s/aside", f.root)
			testing.expectf(t, exists(tree_of(f)) && identity(tree_of(f)) != original, "%v: the replacement is gone", point)
			testing.expect_value(t, exists(fmt.tprintf("%s/%s", aside, MARKER_NAME)), point == .Before_Marker)
			testing.expect(t, exists(record_of(f)))
			testing.expect_value(t, out.results.pending, u64(1))
			testing.expect_value(t, charge(f), header_bytes())
			armed = {}
			assert(posix.rmdir(c_path(tree_of(f))) == .OK)
			assert(posix.rename(c_path(aside), c_path(tree_of(f))) == 0)
			completes_once(t, f, "restored")
		}
	}
}

// A custom root: the marker is the only proof inside the directory, and the run
// is cut on each side of its removal. Every run opens the store anew.
@(test)
an_interrupted_removal_outside_the_default_layout_is_finished :: proc(t: ^testing.T) {
	when !FAULTS {
		testing.fail_now(t, "build the deletion tests with GCDELETE_FAULTS")
	} else {
		for point in ([2]Fault_Point{.Before_Marker, .Before_Rmdir}) {
			f := fixture()
			add_session(f, "old", "old", "", "completed", OLD_TIME)
			add_session(f, "bare", "bare", "", "completed", OLD_TIME)
			tree := fmt.tprintf("%s/old", f.artifacts)
			bare := fmt.tprintf("%s/bare", f.artifacts)
			record := fmt.tprintf("%s/.noko-cleanup.old", f.artifacts)
			marked := fmt.tprintf("%s/%s", tree, MARKER_NAME)
			make_directory(tree)
			make_directory(bare)
			write_file(marked, marker("old", f.sessions))
			write_file(fmt.tprintf("%s/result", tree), "data")
			r := request(f)
			r.default_layout = false

			armed = {point = point, fixture = f, stop = true}
			fault_hook = inject
			out := apply(r)
			fault_hook = nil
			testing.expect_value(t, armed.ran, 1)
			testing.expect_value(t, out.results.removed_count, u64(2))
			testing.expect_value(t, out.results.pending, u64(2))
			testing.expect(t, exists(tree) && exists(record) && !exists(fmt.tprintf("%s/result", tree)))
			testing.expect_value(t, exists(marked), point == .Before_Marker)

			// A preview lists the unrelated directory only, and changes nothing.
			preview := r
			preview.mode = .Preview
			seen := apply(preview)
			testing.expect_value(t, len(seen.skipped), 1)
			testing.expect_value(t, skipped_reason(seen.skipped, tree), "")
			testing.expect(t, exists(tree) && exists(record))

			if point == .Before_Rmdir {
				// Something else under the name is not the recorded directory.
				aside := fmt.tprintf("%s/aside", f.root)
				assert(posix.rename(c_path(tree), c_path(aside)) == 0)
				make_directory(tree)
				replaced := apply(r)
				testing.expect_value(t, skipped_reason(replaced.skipped, tree), "artifactRootNotBoundToStore")
				testing.expect_value(t, replaced.results.pending, u64(2))
				testing.expect(t, exists(tree))
				write_file(marked, marker("old", "/somewhere/else"))
				foreign_run := apply(r)
				testing.expect_value(t, skipped_reason(foreign_run.skipped, tree), "artifactOwnedByAnotherStore")
				testing.expect(t, exists(marked))
				assert(posix.unlink(c_path(marked)) == .OK)
				assert(posix.rmdir(c_path(tree)) == .OK)
				assert(posix.rename(c_path(aside), c_path(tree)) == 0)
			}

			done := apply(r)
			testing.expect_value(t, done.state, gs.Store_State.Done)
			testing.expect_value(t, done.results.pending, u64(1)) // bare has no proof
			testing.expect(t, !exists(tree) && !exists(record))
			testing.expect_value(t, skipped_reason(done.skipped, bare), "artifactRootNotBoundToStore")
			testing.expect(t, exists(bare))
			again := apply(r)
			testing.expect_value(t, again.results.pending, u64(1))
			testing.expect_value(t, count(f, "SELECT count(*) FROM session_retention_tombstones WHERE session_id='old' AND cleanup_pending=0"), i64(1))
		}
		occupied_record_names(t)
		swapped_and_interrupted_records(t)
		replaced_directories(t)
		a_changed_stage_is_kept(t)
		an_unrecorded_reason_fails_the_run(t)
		interrupted_transfers_are_bounded(t)
	}
}
