#+test
#+build darwin
package managerjournal

// The production journal over a real private ledger. Only the run evidence is
// synthetic, so the head of a run that stays open can advance. The offline
// command line cannot do that.

import "core:strings"
import "core:sys/posix"
import "core:testing"
import mp "../managerpolicy"

@(private = "file")
ZEROS :: "0000000000000000000000000000000000000000000000000000000000000000"
@(private = "file")
RUN_ID :: 7
@(private = "file")
ADMITTED :: 2
@(private = "file")
ADVANCED :: 3

@(test)
test_pending_work_is_not_delivered_after_the_head_advances :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	parent := posix.realpath(".raven", raw_data(buf[:]))
	if parent == nil { testing.fail_now(t, "cannot resolve the Raven fixture directory") }
	n := len(string(parent))
	suffix := "/manager-journal-XXXXXX"
	if n + len(suffix) >= len(buf) { testing.fail_now(t, "fixture path too long") }
	copy(buf[n:], suffix)
	buf[n + len(suffix)] = 0
	if posix.mkdtemp(raw_data(buf[:])) == nil { testing.fail_now(t, "cannot create the fixture store") }
	root := string(buf[:n + len(suffix)])
	ledger_dir := strings.concatenate({root, "/", LEDGER_DIR}, context.temp_allocator)
	ledger := strings.concatenate({ledger_dir, "/", LEDGER_DB}, context.temp_allocator)
	// Only what this fixture and its journal created.
	defer {
		_ = posix.unlink(strings.clone_to_cstring(ledger, context.temp_allocator))
		_ = posix.rmdir(strings.clone_to_cstring(ledger_dir, context.temp_allocator))
		_ = posix.rmdir(strings.clone_to_cstring(root, context.temp_allocator))
	}
	fd := posix.open(strings.clone_to_cstring(root, context.temp_allocator), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 { testing.fail_now(t, "cannot open the fixture store") }
	defer posix.close(fd)
	meta: posix.stat_t
	if posix.fstat(fd, &meta) != .OK { testing.fail_now(t, "cannot inspect the fixture store") }

	binding := [?]u8{'b', 'i', 'n', 'd'}
	digests: [ADVANCED + 1][32]u8
	digests[ADMITTED] = ADMITTED
	digests[ADVANCED] = ADVANCED
	ev := Evidence{
		root = root, root_fd = i32(fd), root_device = u64(u32(meta.st_dev)), root_inode = u64(meta.st_ino),
		run_id = RUN_ID, revision = ADMITTED, definition = ZEROS, binding = binding[:], digests = digests[:],
	}
	req := mp.Request{
		op = .Send, run_id = RUN_ID, workflow = ZEROS, manager = "m", revision = ADMITTED, key = "k", body = "late",
		wire = mp.Wire{named = true, keyed = true, texted = true},
	}

	refused := execute(&ev, req, {refuse = true}, context.allocator, .GraphQL)
	testing.expect_value(t, refused.code, mp.Code.Continuation_Failed)
	destroy(&refused)

	// Leave the state of a stop between the two commits.
	{
		db, state := open_ledger(&ev)
		if state != .Ready { testing.fail_now(t, "the fixture ledger is not ready") }
		defer _ = sqlite3_close(db)
		testing.expect(t, execute_sql(db, "UPDATE publications SET status=0 WHERE status=2", want = 1))
	}

	// A later launch at the advanced head finds the receipt and delivers nothing.
	ev.revision = ADVANCED
	later := req
	later.revision = ADVANCED
	stale := execute(&ev, later, {}, context.allocator, .GraphQL)
	testing.expect_value(t, stale.code, mp.Code.Unavailable)
	testing.expect(t, stale.duplicate && stale.message.status == .Pending)
	destroy(&stale)
	{
		db, state := open_ledger(&ev)
		if state != .Ready { testing.fail_now(t, "the fixture ledger did not reopen") }
		defer _ = sqlite3_close(db)
		testing.expect(t, count_is(db, "SELECT count(*) FROM publications WHERE status=0", 1))
		testing.expect(t, count_is(db, "SELECT count(*) FROM publications", 1))
		testing.expect(t, count_is(db, "SELECT count(*) FROM inbox", 0))
	}

	// Control. The same pending row is delivered at its admitted head.
	ev.revision = ADMITTED
	recovered := execute(&ev, req, {}, context.allocator, .GraphQL)
	testing.expect_value(t, recovered.code, mp.Code.None)
	testing.expect(t, recovered.duplicate && recovered.message.status == .Delivered)
	destroy(&recovered)
}
