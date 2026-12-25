#+test
#+build darwin
package main

// Replacement of the board during the one committed read, with the real store
// path and the production detail_read. The store barrier fires after the image
// bytes were read and before the read point is confirmed, so a real commit or a
// byte-identical file replacement lands inside the read. This file has content
// only in a verification build with -define:WORKBOARD_READ_BARRIER=true. In a
// normal build the barrier, the trace and these tests do not exist.

DETAIL_BARRIER_BUILD :: #config(WORKBOARD_READ_BARRIER, false)

// Imports cannot live in a when block, so they are file level and required, which
// keeps a normal -vet build from rejecting them as unused.
@(require) import "core:c"
@(require) import "core:fmt"
@(require) import "core:strings"
@(require) import "core:sys/posix"
@(require) import "core:testing"
@(require) import rs "../../runtimesession"
@(require) import wb "../../workboard"
@(require) import store "../../workboard/store"
@(require) import workcli "../../workcli"
@(require) import wd "../../workdetail"
@(require) import wv "../../workview"
@(require) import gql "../../../vendor/odin-graphql/graphql"

when DETAIL_BARRIER_BUILD {

BB_NEWER_SENTINEL :: "CANARY-NEWER-COMMIT"

// One private board and the facts the fire procs need.
Barrier_Board :: struct {
	root:    string,
	task:    wb.Task_ID,
	version: u64,
	fired:   int,
	applied: bool, // the replacement itself succeeded
}

@(private = "file")
bb_open :: proc(root: string) -> (st: ^store.Store, ok: bool) {
	fd := i32(posix.open(strings.clone_to_cstring(root, context.temp_allocator), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if fd < 0 { return nil, false }
	defer posix.close(posix.FD(fd))
	opened, why := store.open(fd, context.allocator)
	return opened, why == .None
}

// A private 0700 board in the isolated TMPDIR with one registered topic and one
// task. The root is resolved so the no-follow walk of the read accepts it.
@(private = "file")
bb_make :: proc(t: ^testing.T) -> (board: Barrier_Board) {
	base := posix.getenv("TMPDIR")
	if base == nil || len(string(base)) == 0 { testing.fail_now(t, "no private TMPDIR") }
	template := make([]u8, 512, context.temp_allocator)
	text := strings.concatenate({string(base), "/detail-barrier.XXXXXX"}, context.temp_allocator)
	if len(text) >= len(template) { testing.fail_now(t, "TMPDIR too long") }
	copy(template, text)
	if posix.mkdtemp(raw_data(template)) == nil { testing.fail_now(t, "cannot create the private board directory") }
	resolved: [1024]u8
	if posix.realpath(cstring(raw_data(template)), raw_data(resolved[:])) == nil { testing.fail_now(t, "cannot resolve the board directory") }
	board.root = strings.clone(string(cstring(raw_data(resolved[:]))), context.temp_allocator)
	st, ok := bb_open(board.root)
	if !ok { testing.fail_now(t, "cannot open the new board") }
	defer store.close(st)
	r := store.apply(st, 0, wb.Register_Topic{topic = dt_topic()})
	testing.expect_value(t, r.reason, wb.Reason.None)
	r = store.apply(st, r.version, wb.Create{topic = dt_topic(), kind = .Task, title = "barrier task"})
	testing.expect_value(t, r.reason, wb.Reason.None)
	board.task, board.version = r.task, r.version
	return board
}

@(private = "file")
bb_drop :: proc(board: Barrier_Board) {
	for name in ([]string{"board.img", "board.copy"}) {
		posix.unlink(strings.clone_to_cstring(strings.concatenate({board.root, "/", name}, context.temp_allocator), context.temp_allocator))
	}
	posix.rmdir(strings.clone_to_cstring(board.root, context.temp_allocator))
}

// A real commit through another handle. It publishes a new image by rename, so
// the board has a new epoch and a new inode before the read confirms its point.
@(private = "file")
bb_fire_commit :: proc(ctx: rawptr) {
	board := cast(^Barrier_Board)ctx
	board.fired += 1
	st, ok := bb_open(board.root)
	if !ok { return }
	defer store.close(st)
	r := store.apply(st, board.version, wb.Add_Comment{task = board.task, body = BB_NEWER_SENTINEL})
	board.applied = r.reason == .None && r.changed
}

// A replacement of the image by a byte-identical copy with a new inode, the
// same version and no visible change of content.
@(private = "file")
bb_fire_replace :: proc(ctx: rawptr) {
	board := cast(^Barrier_Board)ctx
	board.fired += 1
	image := strings.clone_to_cstring(strings.concatenate({board.root, "/board.img"}, context.temp_allocator), context.temp_allocator)
	copy_path := strings.clone_to_cstring(strings.concatenate({board.root, "/board.copy"}, context.temp_allocator), context.temp_allocator)
	source := i32(posix.open(image, {.NOFOLLOW, .CLOEXEC}))
	if source < 0 { return }
	defer posix.close(posix.FD(source))
	bytes := make([]u8, 1 << 16, context.temp_allocator)
	n := int(posix.read(posix.FD(source), raw_data(bytes), c.size_t(uint(len(bytes)))))
	if n <= 0 || n == len(bytes) { return }
	target := i32(posix.open(copy_path, {.WRONLY, .CREAT, .EXCL, .CLOEXEC}, {.IRUSR, .IWUSR}))
	if target < 0 { return }
	written := int(posix.write(posix.FD(target), raw_data(bytes), c.size_t(uint(n))))
	posix.close(posix.FD(target))
	if written != n { posix.unlink(copy_path); return }
	board.applied = posix.rename(copy_path, image) == 0
}

@(private = "file")
bb_fire_nothing :: proc(ctx: rawptr) {
	(cast(^Barrier_Board)ctx).fired += 1
}

@(private = "file")
bb_server :: proc(t: ^testing.T, server: ^Detail_Server, board: Barrier_Board, profile: wd.Profile) {
	task := board.task if profile == .Show else wb.Task_ID(0)
	testing.expect(t, detail_server_init(server, profile, board.root, dt_topic(), task, detail_read, nil))
	testing.expect(t, detail_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session) && rs.rs_identify(&server.session, true))
}

@(private = "file")
bb_run :: proc(server: ^Detail_Server, document: string) -> (text: string, outcome: gql.Outcome) {
	body := strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
	response, err := detail_server_execute_proc(rawptr(server), detail_principal(server), transmute([]byte)body, work_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

Barrier_Seen :: struct {
	calls:   int,
	version: u64,
}

@(private = "file")
bb_consume :: proc(ctx: rawptr, view: ^wv.View, version: u64) -> bool {
	seen := cast(^Barrier_Seen)ctx
	seen.calls += 1
	seen.version = version
	return true
}

// Every resource of one read that got as far as the snapshot and failed there.
// Nothing was projected, so no state, view or callback exists to release.
@(private = "file")
BB_FAILED_AT_SNAPSHOT :: workcli.Read_Trace{dir_opens = 1, dir_closes = 1, store_opens = 1, store_closes = 1, snapshots = 1}

// A complete successful read releases the view, the state, the store and the
// descriptor once each.
@(private = "file")
BB_COMPLETE :: workcli.Read_Trace{dir_opens = 1, dir_closes = 1, store_opens = 1, store_closes = 1, snapshots = 1, callbacks = 1, state_releases = 1, view_releases = 1}

@(private = "file")
bb_expect_refusal :: proc(t: ^testing.T, board: ^Barrier_Board, server: ^Detail_Server, text: string, outcome: gql.Outcome, label: string) {
	testing.expectf(t, outcome != gql.Outcome.Data, "%s: answered with data: %s", label, text)
	testing.expectf(t, strings.contains(text, `"data":null`) && strings.contains(text, "RESOLVER"), "%s: not RESOLVER with null data: %s", label, text)
	testing.expectf(t, !strings.contains(text, BB_NEWER_SENTINEL) && !strings.contains(text, board.root) && !strings.contains(text, "storeVersion\":\""), "%s: leaked: %s", label, text)
	testing.expectf(t, board.fired == 1 && board.applied, "%s: the replacement was not applied exactly once", label)
	testing.expect_value(t, server.reads, 1)
	testing.expect_value(t, workcli.read_trace, BB_FAILED_AT_SNAPSHOT)
	// The failed read is settled once. A second request never opens anything.
	_, _ = bb_run(server, DT_SHOW if server.profile == .Show else DT_LANES)
	testing.expect_value(t, server.reads, 1)
	testing.expect_value(t, workcli.read_trace, BB_FAILED_AT_SNAPSHOT)
}

// A commit lands after the read started and before it is published. The read
// must fail with RESOLVER and null data, no untrusted callback runs, and every
// resource is released once. A fresh read afterwards sees the new version, so the
// refusal was caused by the change and not by a broken read path.
@(test)
commit_during_read_is_a_resolver_error_without_callback :: proc(t: ^testing.T) {
	for profile in ([]wd.Profile{.Show, .Lanes}) {
		board := bb_make(t)
		defer bb_drop(board)
		workcli.read_trace_reset()
		workcli.read_trace_arm(bb_fire_commit, rawptr(&board))
		server: Detail_Server
		bb_server(t, &server, board, profile)
		text, outcome := bb_run(&server, DT_SHOW if profile == .Show else DT_LANES)
		bb_expect_refusal(t, &board, &server, text, outcome, "commit")
		workcli.read_trace_reset()
		seen: Barrier_Seen
		fresh: bool
		if profile == .Show {
			fresh = workcli.read_show(board.root, dt_topic(), board.task, {}, &seen, bb_consume)
		} else {
			fresh = workcli.read_lanes(board.root, dt_topic(), {}, &seen, bb_consume)
		}
		testing.expect(t, fresh)
		testing.expect_value(t, seen.calls, 1)
		testing.expect_value(t, seen.version, board.version + 1)
		testing.expect_value(t, workcli.read_trace, BB_COMPLETE)
	}
}

// The file is replaced by an identical copy with a new inode and the same
// version. The read still cannot confirm its read point and fails the same way.
@(test)
identical_replacement_during_read_is_a_resolver_error_without_callback :: proc(t: ^testing.T) {
	for profile in ([]wd.Profile{.Show, .Lanes}) {
		board := bb_make(t)
		defer bb_drop(board)
		workcli.read_trace_reset()
		workcli.read_trace_arm(bb_fire_replace, rawptr(&board))
		server: Detail_Server
		bb_server(t, &server, board, profile)
		text, outcome := bb_run(&server, DT_SHOW if profile == .Show else DT_LANES)
		bb_expect_refusal(t, &board, &server, text, outcome, "replacement")
		workcli.read_trace_reset()
		seen: Barrier_Seen
		fresh := workcli.read_lanes(board.root, dt_topic(), {}, &seen, bb_consume)
		testing.expect(t, fresh)
		testing.expect_value(t, seen.version, board.version)
		testing.expect_value(t, workcli.read_trace, BB_COMPLETE)
	}
}

// Control. The barrier fires once at the same point and changes nothing. The
// read must succeed with exactly one callback and release everything once, so
// the two failures above come from the replacement alone.
@(test)
barrier_without_change_leaves_the_read_complete :: proc(t: ^testing.T) {
	for profile in ([]wd.Profile{.Show, .Lanes}) {
		board := bb_make(t)
		defer bb_drop(board)
		workcli.read_trace_reset()
		workcli.read_trace_arm(bb_fire_nothing, rawptr(&board))
		server: Detail_Server
		bb_server(t, &server, board, profile)
		text, outcome := bb_run(&server, DT_SHOW if profile == .Show else DT_LANES)
		testing.expect_value(t, outcome, gql.Outcome.Data)
		version_text := strings.concatenate({`"storeVersion":"`, fmt.tprintf("%d", board.version), `"`}, context.temp_allocator)
		testing.expect(t, strings.contains(text, version_text), text)
		testing.expect_value(t, board.fired, 1)
		testing.expect_value(t, server.reads, 1)
		testing.expect_value(t, workcli.read_trace, BB_COMPLETE)
	}
}

} // when DETAIL_BARRIER_BUILD
