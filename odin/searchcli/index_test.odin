#+test
#+build darwin
package searchcli

// Tests of the explicit persistent index actions. Every case runs against
// real private stores built through the public store APIs and a real index
// directory with real Hako SQLite files. The disposable search of the same
// snapshot is the independent reference for every query.

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import rt "../retrieval"
import si "../searchindex"
import wb "../workboard"

@(private = "file")
index_private_dir :: proc(path: string) -> (fd: i32, ok: bool) {
	c := strings.clone_to_cstring(path, context.temp_allocator)
	if posix.mkdir(c, transmute(posix.mode_t)u16(0o700)) != .OK {return -1, false}
	if posix.chmod(c, transmute(posix.mode_t)u16(0o700)) != .OK {return -1, false}
	fd = i32(posix.open(c, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	return fd, fd >= 0
}

@(private = "file")
index_path :: proc(r: ^Rig) -> string {
	return fmt.tprintf("%s/index", r.root)
}

@(private = "file")
index_open :: proc(t: ^testing.T, r: ^Rig) -> bool {
	fd, ok := index_private_dir(index_path(r))
	if !testing.expect(t, ok) {return false}
	posix.close(posix.FD(fd))
	return true
}

@(private = "file")
build_request :: proc() -> Request {
	return Request{scope = .All, mode = .Literal, limit = DEFAULT_LIMIT}
}

@(private = "file")
run_idx :: proc(r: ^Rig, action: Index_Action, req: Request, hook: ^Host = nil) -> (Index_Result, Failure) {
	host := Host{}
	if hook != nil {host = hook^}
	host.bindings = rig_bindings(r)
	return execute_index(&host, action, req, index_path(r))
}

@(private = "file")
rebuild_ok :: proc(t: ^testing.T, r: ^Rig) -> (rep: si.Report, ok: bool) {
	res, f := run_idx(r, .Rebuild, build_request())
	if !testing.expect_value(t, f, Failure.None) {return {}, false}
	return res.report, true
}

@(private = "file")
file_text :: proc(path: string) -> string {
	c := strings.clone_to_cstring(path, context.temp_allocator)
	fd := i32(posix.open(c, {.CLOEXEC}))
	if fd < 0 {return ""}
	defer posix.close(posix.FD(fd))
	buf := make([]u8, 1 << 16, context.temp_allocator)
	n := posix.read(posix.FD(fd), raw_data(buf), uint(len(buf)))
	if n < 0 {return ""}
	return string(buf[:int(n)])
}

@(private = "file")
exists :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK
}

@(private = "file")
same_rows :: proc(t: ^testing.T, got, want: []Row, what: string) {
	if !testing.expectf(t, len(got) == len(want), "%s: %d rows, want %d", what, len(got), len(want)) {return}
	for g, i in got {
		testing.expectf(t, g.doc_key == want[i].doc_key && g.title == want[i].title && g.snippet == want[i].snippet && g.rank == want[i].rank, "%s row %d differs", what, i)
	}
}

// The indexed query must equal disposable search on the same snapshot.
@(private = "file")
compare_query :: proc(t: ^testing.T, r: ^Rig, req: Request, what: string) {
	want, wf := run_search(r, req)
	if !testing.expectf(t, wf == .None, "%s disposable: %v", what, wf) {return}
	defer results_release(&want)
	got, gf := run_idx(r, .Query, req)
	if !testing.expectf(t, gf == .None, "%s indexed: %v", what, gf) {return}
	defer index_result_release(&got)
	same_rows(t, got.rows.rows, want.rows, what)
}

@(test)
index_query_equals_disposable_search :: proc(t: ^testing.T) {
	r, ok := rig_standard(t, "index-equal-")
	if !ok {return}
	defer rig_close(&r)
	for i in 0 ..< 3 {rig_task(t, &r, "topic:ops", fmt.tprintf("alpha %d decoy", i))}
	rig_note(t, &r, 2, "ops", nil, "# accents\ncafé café 日本語 and punctuation (a+b)")
	if !index_open(t, &r) {return}
	rep, rok := rebuild_ok(t, &r)
	if !rok {return}
	testing.expect_value(t, rep.generation, u64(1))
	testing.expect_value(t, rep.docs, 6)
	for mode in ([]rt.Match_Mode{.Literal, .Word}) {
		for scope in ([]Scope{.All, .Tasks, .Notes, .Work}) {
			for q in ([]string{"quartzneedle", "日", "日本", "日本語", "café", "café", "punctuation", "alpha", "missingterm"}) {
				req := request(q, scope, mode)
				// Narrow scopes cannot widen the corpus, so notes-only needs the board too.
				compare_query(t, &r, req, fmt.tprintf("%v %v %q", mode, scope, q))
			}
		}
	}
	limited := request("alpha", .Tasks, .Word, 2)
	compare_query(t, &r, limited, "limit")
}

@(test)
index_status_follows_commits_and_sync_converges :: proc(t: ^testing.T) {
	r, ok := rig_standard(t, "index-sync-")
	if !ok {return}
	defer rig_close(&r)
	if !index_open(t, &r) {return}
	if _, rok := rebuild_ok(t, &r); !rok {return}
	st, f := run_idx(&r, .Status, build_request())
	if !testing.expect_value(t, f, Failure.None) {return}
	testing.expect(t, st.fresh[SOURCE_BOARD] && st.fresh[SOURCE_NOTES] && st.grant)
	testing.expect_value(t, st.info.vector.version[SOURCE_BOARD], r.bver)
	// An untouched sync is a no-op and leaves the head bytes alone.
	head_before := strings.clone(file_text(fmt.tprintf("%s/head", index_path(&r))), context.temp_allocator)
	same, sf := run_idx(&r, .Sync, build_request())
	if !testing.expect_value(t, sf, Failure.None) {return}
	testing.expect(t, same.report.unchanged)
	testing.expect_value(t, file_text(fmt.tprintf("%s/head", index_path(&r))), head_before)

	rig_task(t, &r, "topic:ops", "freshneedle task")
	st2, f2 := run_idx(&r, .Status, build_request())
	if !testing.expect_value(t, f2, Failure.None) {return}
	testing.expect(t, !st2.fresh[SOURCE_BOARD] && st2.fresh[SOURCE_NOTES])
	// A stale index is never silently synced and never falls back.
	_, qf := run_idx(&r, .Query, request("freshneedle"))
	testing.expect_value(t, qf, Failure.Mismatch)
	// The notes-only component is still valid under its own check.
	nres, nf := run_idx(&r, .Query, request("日本", .Notes))
	if testing.expect_value(t, nf, Failure.None) {index_result_release(&nres)}

	moved, mf := run_idx(&r, .Sync, build_request())
	if !testing.expect_value(t, mf, Failure.None) {return}
	testing.expect_value(t, moved.report.generation, u64(2))
	testing.expect_value(t, moved.report.upserted, 1)
	testing.expect_value(t, moved.report.removed, 0)
	testing.expect(t, !exists(fmt.tprintf("%s/gen-1", index_path(&r))))
	compare_query(t, &r, request("freshneedle"), "after sync")
}

@(test)
index_edit_delete_and_tombstones_leave_no_hits :: proc(t: ^testing.T) {
	r, ok := rig_standard(t, "index-tomb-")
	if !ok {return}
	defer rig_close(&r)
	task := rig_task(t, &r, "topic:ops", "retiredneedle task")
	rig_note(t, &r, 3, "ops", nil, "# gone\nvanishingneedle body")
	if !index_open(t, &r) {return}
	if _, rok := rebuild_ok(t, &r); !rok {return}
	rig_retitle(t, &r, task, "renamedtask")
	rig_delete_note(t, &r, 3, 1, "ops")
	sres, sf := run_idx(&r, .Sync, build_request())
	if !testing.expect_value(t, sf, Failure.None) {return}
	testing.expect_value(t, sres.report.upserted, 1)
	testing.expect_value(t, sres.report.removed, 1)
	for q in ([]string{"retiredneedle", "vanishingneedle"} ) {
		for mode in ([]rt.Match_Mode{.Literal, .Word}) {
			got, f := run_idx(&r, .Query, request(q, .All, mode))
			if testing.expect_value(t, f, Failure.None) {
				testing.expectf(t, len(got.rows.rows) == 0, "%q still hits", q)
				index_result_release(&got)
			}
		}
	}
	compare_query(t, &r, request("renamedtask"), "retitled")
}

@(test)
index_interrupted_build_keeps_old_head_and_retry_converges :: proc(t: ^testing.T) {
	r, ok := rig_standard(t, "index-crash-")
	if !ok {return}
	defer rig_close(&r)
	if !index_open(t, &r) {return}
	if _, rok := rebuild_ok(t, &r); !rok {return}
	head := fmt.tprintf("%s/head", index_path(&r))
	before := strings.clone(file_text(head), context.temp_allocator)
	rig_task(t, &r, "topic:ops", "afterneedle task")

	Cut :: struct {
		at: si.Phase,
	}
	cut := Cut{.After_Literal}
	hook := Host {
		data = &cut,
		index_fail = proc(data: rawptr, p: si.Phase) -> bool {return p == (^Cut)(data).at},
	}
	// Failing after one mode, then before the rename: the old head is untouched.
	for phase in ([]si.Phase{.After_Literal, .After_Word, .Before_Rename}) {
		cut.at = phase
		_, f := run_idx(&r, .Rebuild, build_request(), &hook)
		testing.expect_value(t, f, Failure.Interrupted)
		testing.expect_value(t, file_text(head), before)
		// A stale generation never answers.
		_, qf := run_idx(&r, .Query, request("afterneedle"))
		testing.expect_value(t, qf, Failure.Mismatch)
	}
	// Retry converges to the current vector with a new identity.
	rep, rok := rebuild_ok(t, &r)
	if !rok {return}
	testing.expect(t, rep.generation > 2)
	compare_query(t, &r, request("afterneedle"), "after retry")
	// Orphans of the interrupted attempts and the old generation are retired.
	testing.expect(t, !exists(fmt.tprintf("%s/gen-1", index_path(&r))))
	testing.expect(t, !exists(fmt.tprintf("%s/gen-2", index_path(&r))))
}

@(test)
index_after_rename_failure_is_uncertain_and_retry_is_noop :: proc(t: ^testing.T) {
	r, ok := rig_standard(t, "index-uncertain-")
	if !ok {return}
	defer rig_close(&r)
	if !index_open(t, &r) {return}
	hook := Host {
		index_fail = proc(data: rawptr, p: si.Phase) -> bool {return p == .After_Rename},
	}
	_, f := run_idx(&r, .Rebuild, build_request(), &hook)
	testing.expect_value(t, f, Failure.Uncertain)
	// The new head is the one intact tuple; the reopened state is complete.
	st, sf := run_idx(&r, .Status, build_request())
	if !testing.expect_value(t, sf, Failure.None) {return}
	testing.expect_value(t, st.info.generation, u64(1))
	testing.expect(t, st.fresh[SOURCE_BOARD] && st.fresh[SOURCE_NOTES])
	retry, rf := run_idx(&r, .Sync, build_request())
	if testing.expect_value(t, rf, Failure.None) {testing.expect(t, retry.report.unchanged)}
}

@(test)
index_requires_current_authority_and_matching_grant :: proc(t: ^testing.T) {
	r, ok := rig_standard(t, "index-grant-")
	if !ok {return}
	defer rig_close(&r)
	if !index_open(t, &r) {return}
	if _, rok := rebuild_ok(t, &r); !rok {return}

	Grant_State :: struct {
		active: bool,
		epoch:  u64,
	}
	gs := Grant_State{true, 1}
	hook := Host {
		data = &gs,
		authority = proc(data: rawptr, state: ^wb.State, allocator: mem.Allocator) -> (Authority, bool) {
			g := (^Grant_State)(data)
			a, f := owner_authority(Board_Binding{topic = "topic:ops"}, state, allocator)
			if f != .None {return {}, false}
			a.active, a.epoch = g.active, g.epoch
			a.board.active, a.board.epoch = g.active, g.epoch
			return a, true
		},
	}
	good, f := run_idx(&r, .Query, request("quartzneedle"), &hook)
	if testing.expect_value(t, f, Failure.None) {
		testing.expect_value(t, len(good.rows.rows), 2)
		index_result_release(&good)
	}
	// Revocation: nothing is ranked or shown, status needs authority too.
	gs.active = false
	_, rf := run_idx(&r, .Query, request("quartzneedle"), &hook)
	testing.expect_value(t, rf, Failure.Denied)
	_, sf := run_idx(&r, .Status, build_request(), &hook)
	testing.expect_value(t, sf, Failure.Denied)
	// A regrant at a new epoch is not the grant the generation was built for.
	gs = Grant_State{true, 2}
	_, ef := run_idx(&r, .Query, request("quartzneedle"), &hook)
	testing.expect_value(t, ef, Failure.Mismatch)
	_, sync_f := run_idx(&r, .Sync, build_request(), &hook)
	testing.expect_value(t, sync_f, Failure.None)
	again, af := run_idx(&r, .Query, request("quartzneedle"), &hook)
	if testing.expect_value(t, af, Failure.None) {index_result_release(&again)}
}

@(test)
index_refuses_corruption_and_rebuild_recovers :: proc(t: ^testing.T) {
	r, ok := rig_standard(t, "index-corrupt-")
	if !ok {return}
	defer rig_close(&r)
	if !index_open(t, &r) {return}
	if _, rok := rebuild_ok(t, &r); !rok {return}
	// A reader never changes a valid generation.
	word := fmt.tprintf("%s/gen-1/word.db", index_path(&r))
	lit := fmt.tprintf("%s/gen-1/literal.db", index_path(&r))
	w0, l0 := strings.clone(file_text(word), context.temp_allocator), strings.clone(file_text(lit), context.temp_allocator)
	q, qf := run_idx(&r, .Query, request("quartzneedle", .All, .Word))
	if testing.expect_value(t, qf, Failure.None) {index_result_release(&q)}
	q2, qf2 := run_idx(&r, .Query, request("quartzneedle"))
	if testing.expect_value(t, qf2, Failure.None) {index_result_release(&q2)}
	testing.expect(t, file_text(word) == w0 && file_text(lit) == l0)

	fd := i32(posix.open(strings.clone_to_cstring(lit, context.temp_allocator), {.WRONLY, .CLOEXEC}))
	if !testing.expect(t, fd >= 0) {return}
	flip := [1]u8{'X'}
	posix.write(posix.FD(fd), raw_data(flip[:]), 1)
	posix.close(posix.FD(fd))
	for action in ([]Index_Action{.Status, .Sync, .Query}) {
		req := build_request()
		if action == .Query {req = request("quartzneedle")}
		_, f := run_idx(&r, action, req)
		testing.expectf(t, f == .Corrupt, "%v on a corrupt file: %v", action, f)
	}
	rep, rok := rebuild_ok(t, &r)
	if !rok {return}
	testing.expect(t, rep.generation > 1)
	compare_query(t, &r, request("quartzneedle"), "after recovery")
}

@(test)
index_pinned_reader_defers_cleanup_and_new_readers_see_new_head :: proc(t: ^testing.T) {
	r, ok := rig_standard(t, "index-pin-")
	if !ok {return}
	defer rig_close(&r)
	if !index_open(t, &r) {return}
	if _, rok := rebuild_ok(t, &r); !rok {return}
	dfd, wf := walk_dir(index_path(&r))
	if !testing.expect_value(t, wf, Failure.None) {return}
	defer posix.close(posix.FD(dfd))
	reader, rf := si.open_reader(si.Dir{fd = dfd, path = index_path(&r)})
	if !testing.expect_value(t, rf, si.Failure.None) {return}
	testing.expect_value(t, si.reader_info(reader).generation, u64(1))

	rig_task(t, &r, "topic:ops", "swapneedle task")
	moved, mf := run_idx(&r, .Sync, build_request())
	if !testing.expect_value(t, mf, Failure.None) {
		si.reader_close(reader)
		return
	}
	testing.expect_value(t, moved.report.generation, u64(2))
	// The old complete view is intact while pinned; new readers see the new head.
	testing.expect(t, exists(fmt.tprintf("%s/gen-1", index_path(&r))))
	testing.expect_value(t, si.reader_verify(reader), si.Failure.None)
	fresh, ident, ff := si.status(si.Dir{fd = dfd, path = index_path(&r)})
	if testing.expect_value(t, ff, si.Failure.None) {
		testing.expect_value(t, fresh.generation, u64(2))
		if len(ident) > 0 {delete(ident)}
	}
	si.reader_close(reader)
	rig_task(t, &r, "topic:ops", "cleanupneedle task")
	if _, sf := run_idx(&r, .Sync, build_request()); !testing.expect_value(t, sf, Failure.None) {return}
	testing.expect(t, !exists(fmt.tprintf("%s/gen-1", index_path(&r))))
}

@(test)
index_competing_writer_and_missing_index_fail_closed :: proc(t: ^testing.T) {
	r, ok := rig_standard(t, "index-busy-")
	if !ok {return}
	defer rig_close(&r)
	// No directory, then an empty private directory: nothing is created or answered.
	_, f0 := run_idx(&r, .Status, build_request())
	testing.expect_value(t, f0, Failure.Missing_Index)
	if !index_open(t, &r) {return}
	_, f1 := run_idx(&r, .Query, request("quartzneedle"))
	testing.expect_value(t, f1, Failure.Missing_Index)
	_, f2 := run_idx(&r, .Sync, build_request())
	testing.expect_value(t, f2, Failure.Missing_Index)
	testing.expect(t, !exists(fmt.tprintf("%s/head", index_path(&r))))
	// A second writer holds the lock: busy, nothing published.
	lock := i32(posix.open(strings.clone_to_cstring(fmt.tprintf("%s/writer.lock", index_path(&r)), context.temp_allocator), {.CREAT, .RDWR, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if !testing.expect(t, lock >= 0) {return}
	defer posix.close(posix.FD(lock))
	testing.expect_value(t, sc_flock(lock, 2 | 4), i32(0))
	_, f3 := run_idx(&r, .Rebuild, build_request())
	testing.expect_value(t, f3, Failure.Busy)
	testing.expect(t, !exists(fmt.tprintf("%s/head", index_path(&r))))
}

@(test)
index_refuses_unsafe_directories :: proc(t: ^testing.T) {
	r, ok := rig_standard(t, "index-unsafe-")
	if !ok {return}
	defer rig_close(&r)
	// The index may not be a store directory.
	host := Host{bindings = rig_bindings(&r)}
	_, f := execute_index(&host, .Rebuild, build_request(), r.board_dir)
	testing.expect_value(t, f, Failure.Inaccessible)
	// A group-readable directory is not private.
	loose := fmt.tprintf("%s/loose", r.root)
	fd, lok := index_private_dir(loose)
	if !testing.expect(t, lok) {return}
	posix.close(posix.FD(fd))
	posix.chmod(strings.clone_to_cstring(loose, context.temp_allocator), transmute(posix.mode_t)u16(0o750))
	_, f2 := execute_index(&host, .Rebuild, build_request(), loose)
	testing.expect_value(t, f2, Failure.Inaccessible)
}

// --- grammar -----------------------------------------------------------------

@(private = "file")
index_parse_bad :: proc(t: ^testing.T, argv: []string) {
	p, f := parse_index(argv)
	if f == .None {parsed_release(&p)}
	testing.expectf(t, f == .Usage, "%v must be a usage error", argv)
}

@(test)
index_grammar_is_separate_from_plain_search :: proc(t: ^testing.T) {
	p, f := parse_index({"rebuild", "--index", "i", "--board", "b", "--board-topic", "ops"})
	if testing.expect_value(t, f, Parse_Failure.None) {
		testing.expect_value(t, p.action, Index_Action.Rebuild)
		testing.expect_value(t, p.index_dir, "i")
		testing.expect_value(t, p.request.scope, Scope.Work)
		parsed_release(&p)
	}
	q, qf := parse_index({"query", "--index", "i", "--board", "b", "--board-topic", "ops", "--scope", "tasks", "--mode", "word", "x", "y"})
	if testing.expect_value(t, qf, Parse_Failure.None) {
		testing.expect_value(t, q.action, Index_Action.Query)
		testing.expect_value(t, q.request.query, "x y")
		parsed_release(&q)
	}
	h, hf := parse_index({"--help"})
	if testing.expect_value(t, hf, Parse_Failure.None) {
		testing.expect(t, h.help)
		parsed_release(&h)
	}
	// Plain search never accepts an index path.
	p2, f2 := parse({"--index", "i", "--board", "b", "--board-topic", "ops", "x"})
	if f2 == .None {parsed_release(&p2)}
	testing.expect_value(t, f2, Parse_Failure.Usage)
	bind := []string{"--board", "b", "--board-topic", "ops"}
	for action in ([]string{"rebuild", "sync", "status"}) {
		index_parse_bad(t, {action, "--board", "b", "--board-topic", "ops"}) // no index
		index_parse_bad(t, {action, "--index", "i"}) // no binding
		index_parse_bad(t, {action, "--index", "i", "--board", "b", "--board-topic", "ops", "word"}) // no query
		for flag in ([]string{"--scope", "--topic", "--library", "--notebook", "--class", "--mode", "--limit"}) {
			value := "tasks" if flag == "--scope" else "5" if flag == "--limit" else "word" if flag == "--mode" else "x"
			index_parse_bad(t, {action, "--index", "i", bind[0], bind[1], bind[2], bind[3], flag, value})
		}
		index_parse_bad(t, {action, "--index", "i", "--index", "j", bind[0], bind[1], bind[2], bind[3]})
	}
	index_parse_bad(t, {"query", "--board", "b", "--board-topic", "ops", "x"})
	index_parse_bad(t, {"query", "--index", "i", "--board", "b", "--board-topic", "ops"})
	index_parse_bad(t, {"frobnicate", "--index", "i"})
	index_parse_bad(t, {})
	index_parse_bad(t, {"rebuild", "--help"})
}
