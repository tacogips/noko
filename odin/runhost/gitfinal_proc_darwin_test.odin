#+build darwin
#+test
package runhost

import libc "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import fr "../flowrun"
import gf "../gitfinalize"

// The reap of the finalization child. A shell stands in for git.

@(private = "file")
Reap_Probe :: struct {
	interrupts:    int, // waits to answer with EINTR before the real one
	after_kill:    int, // the same, counted from the kill
	kills, reaps:  int,
	waits:         int,
	expire:        ^Gf_Child, // lifetime: the test's, its budget ends at the next reaped or running poll
	failures:      int, // waits to answer with `failure`
	failure:       posix.Errno,
	taken:         bool, // the failing waits still collect an ended child
	block:         bool, // a poll waits for the child to end instead
	late_kills:    int, // kills asked for after the reap; none is sent
}

@(private = "file")
probe_wait :: proc(ctx: rawptr, pid: posix.pid_t, status: ^i32, poll: bool) -> (posix.pid_t, posix.Errno) {
	p := (^Reap_Probe)(ctx)
	p.waits += 1
	if p.interrupts > 0 {
		p.interrupts -= 1
		return -1, .EINTR
	}
	if p.failures > 0 {
		p.failures -= 1
		// As when another waiter took the child: it is collected here and only
		// the error is reported.
		if p.taken && posix.waitpid(pid, status, {}) == pid {p.reaps += 1}
		return -1, p.failure
	}
	got := posix.waitpid(pid, status, {.NOHANG} if poll && !p.block else {})
	if got == pid {p.reaps += 1}
	if poll && p.expire != nil {
		// A successful exit is collected, or the child is found running, and the
		// budget ends right after.
		if got == 0 || got == pid {
			p.expire.budget_ms = 0
			p.expire = nil
		}
	}
	return got, posix.errno() if got < 0 else .NONE
}

@(private = "file")
probe_kill :: proc(ctx: rawptr, pid: posix.pid_t) {
	p := (^Reap_Probe)(ctx)
	p.kills += 1
	// A reaped pid may name another process by now.
	if p.reaps > 0 {
		p.late_kills += 1
		return
	}
	p.interrupts = p.after_kill
	_ = posix.kill(pid, .SIGKILL)
}

@(private = "file")
shell :: proc(t: ^testing.T, c: ^Gf_Child, script: string, p: ^Reap_Probe, budget_ms: int, want_stdin := false) -> bool {
	argv: Gf_Argv
	pushed := gf_argv_push(&argv, "/bin/sh") && gf_argv_push(&argv, "-c") && gf_argv_push(&argv, script)
	if !testing.expect(t, pushed && gf_spawn(c, &argv, want_stdin)) {return false}
	c.wait, c.kill, c.ctx = probe_wait, probe_kill, p
	c.budget_ms = budget_ms
	return true
}

// Every row ends with the child reaped exactly once, its pipes closed and no
// further signal to its pid.
@(private = "file")
finished :: proc(t: ^testing.T, c: ^Gf_Child, p: ^Reap_Probe, kills: int, name: string) {
	testing.expectf(t, !c.live && c.in_fd == -1 && c.out_fd == -1, "%s: still owned", name)
	testing.expectf(t, p.reaps == 1, "%s: %d reaps", name, p.reaps)
	testing.expectf(t, p.kills == kills, "%s: %d kills", name, p.kills)
	waits := p.waits
	testing.expect(t, gf_kill_wait(c))
	testing.expectf(t, p.kills == kills && p.waits == waits, "%s: a reaped pid was signalled again", name)
}

@(test)
a_finished_git_child_is_reaped_within_its_budget :: proc(t: ^testing.T) {
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil) {return}
	defer free(c)
	// The last resort of a failed row; a reaped child is not touched.
	defer if c.live {
		c.kill, c.wait = nil, nil
		_ = gf_kill_wait(c)
	}
	Row :: struct {
		name, script: string,
		probe:        Reap_Probe,
		budget_ms:    int,
		ok:           bool,
		kills:        int,
	}
	// STALL closes its output and then stays.
	STALL :: "exec >&-; exec /bin/sleep 30"
	rows := [?]Row{
		{"clean exit", "exit 0", {}, 5000, true, 0},
		{"clean exit under interrupts", "exit 0", {interrupts = 4}, 5000, true, 0},
		{"failed exit", "exit 3", {}, 5000, false, 0},
		{"late exit is still in time", "exec >&-; exec /bin/sleep 0.2", {}, 5000, true, 0},
		{"stalls after closing", STALL, {}, 300, false, 1},
		{"interrupted before the kill", STALL, {interrupts = 6}, 300, false, 1},
		{"interrupted after the kill", STALL, {after_kill = 6}, 300, false, 1},
	}
	for &row in rows {
		if !shell(t, c, row.script, &row.probe, row.budget_ms) {return}
		start := time.tick_now()
		ok := gf_child_finish(c)
		elapsed := time.tick_since(start)
		testing.expectf(t, ok == row.ok, "%s: %v", row.name, ok)
		testing.expectf(t, elapsed < 10 * time.Second, "%s: took %v", row.name, elapsed)
		finished(t, c, &row.probe, row.kills, row.name)
	}
}

// The budget ends between a poll and what follows it.
@(test)
a_git_exit_observed_after_the_budget_is_not_success :: proc(t: ^testing.T) {
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil && c != nil) {return}
	defer free(c)
	defer if c.live {
		c.kill, c.wait = nil, nil
		_ = gf_kill_wait(c)
	}

	// The first wait of this row blocks until the child ended, so its zero exit is
	// really collected, and the budget ends before the answer arrives.
	p := Reap_Probe{expire = c}
	if !shell(t, c, "exit 0", &p, 5000) {return}
	c.wait = late_reap
	testing.expect(t, !gf_child_finish(c), "a late exit counted")
	finished(t, c, &p, 0, "late clean exit")

	// Still running when the budget ends: one kill and one reap.
	p = {expire = c}
	if !shell(t, c, "exec >&-; exec /bin/sleep 30", &p, 5000) {return}
	testing.expect(t, !gf_child_finish(c))
	finished(t, c, &p, 1, "expired while running")
}

@(private = "file")
late_reap :: proc(ctx: rawptr, pid: posix.pid_t, status: ^i32, poll: bool) -> (posix.pid_t, posix.Errno) {
	p := (^Reap_Probe)(ctx)
	p.waits += 1
	got := posix.waitpid(pid, status, {})
	if got == pid {
		p.reaps += 1
		p.expire.budget_ms = 0
	}
	return got, posix.errno() if got < 0 else .NONE
}

@(test)
an_inconclusive_git_wait_keeps_the_child :: proc(t: ^testing.T) {
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil) {return}
	defer free(c)
	defer if c.live {
		c.kill, c.wait = nil, nil
		_ = gf_kill_wait(c)
	}
	STALL :: "exec >&-; exec /bin/sleep 30"

	// One unexpected error fails the command and the child is killed and reaped.
	p := Reap_Probe{failures = 1, failure = .EINVAL}
	if !shell(t, c, STALL, &p, 5000) {return}
	testing.expect(t, !gf_child_finish(c))
	finished(t, c, &p, 1, "one failed wait")

	// A wait that keeps failing ends without spinning and keeps the child ours,
	// so a later cleanup signals and reaps it.
	p = {failures = 1 + GF_WAIT_FAILURES, failure = .EINVAL}
	if !shell(t, c, STALL, &p, 5000) {return}
	testing.expect(t, !gf_child_finish(c))
	testing.expect(t, c.live && p.reaps == 0 && p.kills == 1 && p.failures == 0, "the child was given up")
	testing.expect(t, gf_kill_wait(c))
	finished(t, c, &p, 2, "cleanup after failed waits")

	// ECHILD is conclusive: the pid is not signalled, then or later.
	p = {failures = 1, failure = .ECHILD, taken = true}
	if !shell(t, c, "exit 0", &p, 5000) {return}
	testing.expect(t, !gf_child_finish(c), "a lost child counted as success")
	finished(t, c, &p, 0, "no child")
}

// Waits fail until the owner has been through several bounded phases; only then
// is the child collected. Both owners that free a record are driven through
// their own exit.
@(test)
a_git_owner_never_frees_a_live_child :: proc(t: ^testing.T) {
	fr.native_ignore_sigpipe()
	// Git fails in a repository that is not there, so both exits are early ones.
	REPO :: "/var/empty/no-repository"
	failures := [?]int{1 + GF_WAIT_FAILURES, 3 * GF_WAIT_FAILURES + 5}
	for count in failures {
		p := Reap_Probe{failures = count, failure = .EINVAL}
		a := Gf_Args{repo = REPO, child_seams = {wait = probe_wait, kill = probe_kill, ctx = &p}}
		for &b in a.req.p {b = '1'}
		for &b in a.req.c {b = '2'}
		testing.expectf(t, gf_git_lineage(&a) == .Lineage, "lineage, %d", count)
		testing.expectf(t, p.failures == 0 && p.reaps == 1, "lineage, %d: %d left, %d reaps", count, p.failures, p.reaps)
		testing.expectf(t, p.kills >= count / GF_WAIT_FAILURES, "lineage, %d: %d kills", count, p.kills)

		p = {failures = count, failure = .EINVAL}
		ref := "refs/heads/main"
		copy(a.req.ref[:], ref)
		a.req.ref_len = len(ref)
		s, serr := new(Session)
		if !testing.expect(t, serr == nil) {return}
		defer free(s)
		s.a = context.allocator
		f := Gf_Final{args = &a}
		reason, sent := gf_publish(s, &f)
		testing.expectf(t, reason == .Unknown && !sent, "publish, %d: %v %v", count, reason, sent)
		testing.expectf(t, p.failures == 0 && p.reaps == 1, "publish, %d: %d left, %d reaps", count, p.failures, p.reaps)
	}
}

// After the commit line the answer is Unknown and sent, the line went out once
// and the release still reaps.
@(test)
a_failed_commit_is_unknown_and_sent_once :: proc(t: ^testing.T) {
	fr.native_ignore_sigpipe()
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil) {return}
	p := Reap_Probe{}
	argv: Gf_Argv
	// Answers the commit, repeats every further line as an error and fails.
	script := "read a; printf 'commit: ok\\n'; while read b; do printf again; done; exit 3"
	pushed := gf_argv_push(&argv, "/bin/sh") && gf_argv_push(&argv, "-c") && gf_argv_push(&argv, script)
	if !testing.expect(t, pushed && gf_spawn(c, &argv, true)) {
		free(c)
		return
	}
	c.wait, c.kill, c.ctx = probe_wait, probe_kill, &p
	p.failures, p.failure = 1 + GF_WAIT_FAILURES, .EINVAL
	reason, sent := gf_commit(c)
	testing.expect(t, reason == .Unknown && sent)
	testing.expectf(t, string(c.buf[:c.n]) == "commit: ok\n", "output %q", string(c.buf[:c.n]))
	testing.expect(t, c.live && c.in_fd == -1 && c.out_fd == -1)
	gf_child_release(c)
	testing.expect(t, !c.live && p.reaps == 1 && p.failures == 0)
	free(c)
}

@(private = "file")
unread_pipe :: proc(t: ^testing.T, c: ^Gf_Child, p: ^Reap_Probe, a: mem.Allocator, launches: ^int) -> ([]u8, bool) {
	text, err := make([]u8, 1 << 20, a)
	if err != nil || raw_data(text) == nil || len(text) != 1 << 20 {return nil, false}
	for &b in text {b = 'x'}
	launches^ += 1
	for b in text {
		if b != 'x' {
			testing.expect(t, false, "unread pipe input is incomplete at launch")
			delete(text, a)
			return nil, false
		}
	}
	if !shell(t, c, "exec /bin/sleep 30", p, 500, true) {
		delete(text, a)
		return nil, false
	}
	return text, true
}

// The guard between prepare and commit can spend the rest of the budget while
// the pipe stays writable.
@(test)
an_expired_git_budget_sends_no_commit_byte :: proc(t: ^testing.T) {
	fr.native_ignore_sigpipe()
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil && c != nil) {return}
	defer free(c)
	defer if c.live {
		c.kill, c.wait = nil, nil
		_ = gf_kill_wait(c)
	}
	// Reports how many bytes reached the child up to end of file.
	COUNT :: "n=$(/usr/bin/wc -c | /usr/bin/tr -d ' '); printf %s \"$n\""
	p := Reap_Probe{}
	if !shell(t, c, COUNT, &p, 5000, true) {return}
	c.budget_ms = 0
	reason, sent := gf_commit(c)
	testing.expect(t, reason == .Unknown && !sent, "an expired commit counted as sent")
	// A fresh budget only to observe what the child received.
	c.budget_ms = 60_000
	testing.expect(t, gf_child_finish(c))
	testing.expectf(t, string(c.buf[:c.n]) == "0", "received %q bytes", string(c.buf[:c.n]))
	finished(t, c, &p, 0, "expired before commit")

	// A child that never reads cannot hold the writer past the budget, and the
	// accepted bytes are reported.
	p = {}
	launches := 0
	f := Fixture_Alloc{backing = context.allocator, fail_at = 1}
	for a in ([2]mem.Allocator{{fixture_allocate, &f}, mem.nil_allocator()}) {
		refused, launched := unread_pipe(t, c, &p, a, &launches)
		if !testing.expect(t, !launched && refused == nil && launches == 0 && !c.live) {
			if refused != nil {delete(refused, a)}
			return
		}
	}
	testing.expect(t, f.calls == 1 && f.live == 0 && f.bad == 0)
	text, launched := unread_pipe(t, c, &p, context.allocator, &launches)
	if !testing.expect(t, launched && launches == 1) {return}
	defer delete(text)
	start := time.tick_now()
	wrote, ok := gf_write(c, string(text))
	testing.expectf(t, !ok && wrote > 0 && wrote < len(text), "wrote %d, %v", wrote, ok)
	testing.expect(t, time.tick_since(start) < 10 * time.Second, "the write was not bounded")
	testing.expect(t, gf_kill_wait(c))
	finished(t, c, &p, 1, "unread input")
}

@(private = "file")
Abort_Lock :: enum {Unknown, Present, Absent}

@(private = "file")
abort_lock :: proc(parent: posix.FD, path: cstring) -> Abort_Lock {
	meta: posix.stat_t
	if posix.fstatat(parent, path, &meta, {.SYMLINK_NOFOLLOW}) == .OK {
		return .Present if posix.S_ISREG(meta.st_mode) else .Unknown
	}
	err := posix.errno()
	return .Absent if err == .ENOENT else .Unknown
}

@(private = "file")
abort_lock_path :: proc(root: string, a: mem.Allocator) -> (cstring, bool) {
	buffer: [posix.PATH_MAX + 1]u8
	path, _, valid := fixture_path(buffer[:], root, "/ref.lock")
	if !valid || strings.contains(path, "\x00") || strings.contains(path, "'") {return nil, false}
	saved, err := strings.clone_to_cstring(path, a)
	return saved, err == nil && saved != nil
}

// An abandoned prepared child sees EOF first and releases its own lock.
// Forced termination leaves that lock for the fixture to remove.
@(test)
an_abandoned_prepared_git_child_is_given_end_of_file :: proc(t: ^testing.T) {
	fr.native_ignore_sigpipe()
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-gf-abort-XXXXXX")
	defer {
		testing.expect_value(t, posix.rmdir(cstring(&tmpl[0])), posix.result.OK)
		testing.expect_value(t, cr_open_under(root), 0)
	}
	parent := posix.open(cstring(&tmpl[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, parent >= 0) {return}
	defer testing.expect_value(t, posix.close(parent), posix.result.OK)
	defer {
		if posix.unlinkat(parent, "ref.lock", {}) != .OK {
			testing.expect_value(t, posix.errno(), posix.Errno.ENOENT)
		}
	}
	sentinel := posix.openat(parent, "witness-file", {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, {.IRUSR, .IWUSR})
	if !testing.expect(t, sentinel >= 0) {return}
	defer testing.expect_value(t, posix.unlinkat(parent, "witness-file", {}), posix.result.OK)
	if !testing.expect_value(t, posix.close(sentinel), posix.result.OK) {return}
	fail := Fixture_Alloc{backing = context.allocator, fail_at = 1}
	refused, accepted := abort_lock_path(root, {fixture_allocate, &fail})
	if !testing.expect(t, !accepted && refused == nil && fail.calls == 1 && fail.live == 0) {return}
	lock_c, ready := abort_lock_path(root, context.allocator)
	if !testing.expect(t, ready) {return}
	defer delete(lock_c)
	lock := string(lock_c)
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil && c != nil) {return}
	defer free(c)
	defer if c.live {
		c.kill, c.wait = nil, nil
		testing.expect(t, gf_kill_wait(c))
	}
	witness := fmt.tprintf(": > '%s'; printf 'prepare: ok\\n'; n=$(/usr/bin/wc -c | /usr/bin/tr -d ' '); /bin/rm '%s'; printf %%s \"$n\"", lock, lock)
	Row :: struct {
		name:   string,
		denied: gf.Reason,
		budget: int,
		want:   gf.Reason,
	}
	rows := [?]Row{
		{"expired before the commit line", .None, 0, .Unknown},
		{"denied", .Revoked, 5000, .Revoked},
		{"denied and expired", .Cancelled, 0, .Cancelled},
	}
	for row in rows {
		p := Reap_Probe{}
		if !shell(t, c, witness, &p, 5000, true) {return}
		if !testing.expectf(t, gf_expect(c, "prepare: ok\n") &&
			abort_lock(parent, "ref.lock") == .Present, "%s: not prepared", row.name) {return}
		c.n = 0
		c.budget_ms = row.budget
		start := time.tick_now()
		reason, sent := gf_conclude(c, row.denied)
		testing.expect(t, time.tick_since(start) < 10 * time.Second)
		testing.expectf(t, reason == row.want && !sent, "%s: %v %v", row.name, reason, sent)
		testing.expectf(t, string(c.buf[:c.n]) == "0", "%s: received %q bytes", row.name, string(c.buf[:c.n]))
		finished(t, c, &p, 0, row.name)
		testing.expect_value(t, abort_lock(parent, "witness-file/ref.lock"), Abort_Lock.Unknown)
		testing.expect_value(t, abort_lock(parent, "ref.lock"), Abort_Lock.Absent)
	}

	stalled := fmt.tprintf(": > '%s'; printf 'prepare: ok\\n'; exec /bin/sleep 30", lock)
	p := Reap_Probe{}
	if !shell(t, c, stalled, &p, 5000, true) {return}
	if !testing.expect(t, gf_expect(c, "prepare: ok\n") && abort_lock(parent, "ref.lock") == .Present) {return}
	c.budget_ms = 0
	start := time.tick_now()
	reason, sent := gf_conclude(c, .None)
	elapsed := time.tick_since(start)
	testing.expect(t, reason == .Unknown && !sent)
	testing.expectf(t, elapsed >= time.Duration(GF_ABORT_MS) * time.Millisecond && elapsed < 10 * time.Second, "abort took %v", elapsed)
	finished(t, c, &p, 1, "stalled")
	testing.expect_value(t, abort_lock(parent, "ref.lock"), Abort_Lock.Present)
}

@(test)
a_git_acknowledgement_is_the_whole_output :: proc(t: ^testing.T) {
	fr.native_ignore_sigpipe()
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil) {return}
	defer free(c)
	defer if c.live {
		c.kill, c.wait = nil, nil
		_ = gf_kill_wait(c)
	}
	p := Reap_Probe{}
	// One write, so the surplus is buffered with the line.
	if !shell(t, c, "printf 'start: ok\\nx'; read a", &p, 5000, true) {return}
	testing.expect(t, !gf_expect(c, "start: ok\n"), "a surplus byte was accepted")
	testing.expect(t, gf_kill_wait(c))

	p = {}
	if !shell(t, c, "printf 'start: '; /bin/sleep 0.2; printf 'ok\\n'; read a || :", &p, 5000, true) {return}
	testing.expect(t, gf_expect(c, "start: ok\n"), "a split line was refused")
	testing.expect(t, gf_child_finish(c))
	finished(t, c, &p, 0, "split line")

	Row :: struct {
		name, script: string,
		reason:       gf.Reason,
	}
	rows := [?]Row{
		{"in time", "read a; printf 'commit: ok\\n'", .None},
		{"split", "read a; printf 'commit:'; /bin/sleep 0.2; printf ' ok\\n'", .None},
		{"late output", "read a; printf 'commit: ok\\n'; /bin/sleep 0.2; printf late", .Unknown},
		{"surplus at once", "read a; printf 'commit: ok\\nlate'", .Unknown},
	}
	for row in rows {
		p = {}
		if !shell(t, c, row.script, &p, 5000, true) {return}
		reason, sent := gf_conclude(c, .None)
		testing.expectf(t, reason == row.reason && sent, "%s: %v %v", row.name, reason, sent)
		gf_child_release(c)
		testing.expectf(t, !c.live && p.reaps == 1, "%s: %d reaps", row.name, p.reaps)
	}
}

// What an isolated fixture process reports through its exit status.
@(private = "file")
SETUP_EXACT :: 40
@(private = "file")
SETUP_REFUSED :: 41
@(private = "file")
SETUP_LEAKED :: 42
@(private = "file")
SETUP_HELD :: 43 // a writer or a surplus descriptor outlived the fixture's own
@(private = "file")
SETUP_UNCLEAN :: 44 // the cleanup left a child or a pipe, or signalled after the reap
@(private = "file")
SETUP_HANDSHAKE :: 45
@(private = "file")
SETUP_COLLECTED :: 46 // the child was gone at the liveness poll
@(private = "file")
SETUP_UNSURE :: 47 // the liveness poll showed nothing
@(private = "file")
SETUP_LOOK :: 48 // the writer's state could not be read
@(private = "file")
SETUP_UNFINISHED :: 49 // no end of file or clean exit within the budget

// Above the soft limit the high writer row leaves the fixture with.
@(private = "file")
HIGH_WRITER :: posix.FD(900)
@(private = "file")
FIXTURE_LIMIT :: 1024

// Forked child only: standard slots on /dev/null, everything above closed.
@(private = "file")
fixture_table :: proc() {
	limit: posix.rlimit
	if posix.getrlimit(.NOFILE, &limit) != .OK {posix._exit(10)}
	if limit.rlim_cur < FIXTURE_LIMIT {
		limit.rlim_cur = FIXTURE_LIMIT
		if posix.setrlimit(.NOFILE, &limit) != .OK {posix._exit(11)}
	}
	// Only this fork's table changes.
	for fd in 3 ..< FIXTURE_LIMIT {posix.close(posix.FD(fd))}
	null := posix.open("/dev/null", {.RDWR})
	for null >= 0 && null < 3 {null = posix.open("/dev/null", {.RDWR})}
	if null != 3 {posix._exit(12)}
	posix.close(null)
}

@(private = "file")
soft_limit :: proc(n: int) -> bool {
	limit: posix.rlimit
	if posix.getrlimit(.NOFILE, &limit) != .OK {return false}
	limit.rlim_cur = auto_cast n
	return posix.setrlimit(.NOFILE, &limit) == .OK
}

// The seams of one forked fixture. p lives in the fixture's frame.
@(private = "file")
watch :: proc(c: ^Gf_Child, p: ^Reap_Probe) {
	c.seams = {wait = probe_wait, kill = probe_kill, ctx = p}
}

// Forked child only, the one way out after a launch attempt; _exit runs no
// defer. Releases a child that is still ours, closes what the launch left open
// and reports SETUP_UNCLEAN instead of code if that was not exact. A record
// that gf_spawn never reset is not for this: its zero descriptors are not ours.
@(private = "file")
fixture_done :: proc(c: ^Gf_Child, p: ^Reap_Probe, code: int) -> ! {
	owned := c.live
	kills, waits := p.kills, p.waits
	gf_child_release(c)
	if owned {kills, waits = p.kills, p.waits}
	gf_close_pipes(c)
	gf_child_release(c)
	_ = gf_kill_wait(c)
	clean := !c.live && c.in_fd == -1 && c.out_fd == -1 && p.kills == kills && p.waits == waits &&
		p.reaps == (1 if c.pid != 0 else 0) && p.late_kills == 0
	posix._exit(libc.int(code if clean else SETUP_UNCLEAN))
}

@(private = "file")
fixture_exit :: proc(pid: posix.pid_t) -> int {
	status: i32
	for {
		got := posix.waitpid(pid, &status, {})
		if got == pid {break}
		if got < 0 && posix.errno() != .EINTR {return -1}
	}
	return int(posix.WEXITSTATUS(status)) if posix.WIFEXITED(status) else -1
}

// Runs one command in a forked fixture that first closes the given standard
// slots, so the runner's own descriptors are never touched. `filled` occupies
// the numbers below it, which puts the launch's own pipe ends above it.
@(private = "file")
closed_slots_fixture :: proc(c: ^Gf_Child, argv: ^Gf_Argv, want_stdin: bool, closed: bit_set[0 ..< 3], want: string, filled := 0) -> int {
	pid := posix.fork()
	if pid < 0 {return -1}
	if pid == 0 {
		fixture_table()
		for fd in 3 ..< filled {
			if posix.dup2(0, posix.FD(fd)) != posix.FD(fd) {posix._exit(14)}
		}
		for slot in 0 ..< 3 {
			if slot in closed {posix.close(posix.FD(slot))}
		}
		p: Reap_Probe
		watch(c, &p)
		if !gf_spawn(c, argv, want_stdin) {fixture_done(c, &p, SETUP_REFUSED)}
		if want_stdin {
			_ = gf_send(c, "in\n")
		}
		if !gf_child_finish(c) {fixture_done(c, &p, SETUP_REFUSED)}
		fixture_done(c, &p, SETUP_EXACT if string(c.buf[:c.n]) == want else 2)
	}
	return fixture_exit(pid)
}

// A launch that fails at a pipe or at the spawn. `limit` of zero keeps the
// limit. Nothing may stay open.
@(private = "file")
refused_fixture :: proc(c: ^Gf_Child, argv: ^Gf_Argv, limit: int, probe := Reap_Probe{}) -> int {
	pid := posix.fork()
	if pid < 0 {return -1}
	if pid == 0 {
		fixture_table()
		if limit > 0 && !soft_limit(limit) {posix._exit(13)}
		p := probe
		watch(c, &p)
		// An unexpected launch is still ours to kill.
		if gf_spawn(c, argv, true) {fixture_done(c, &p, SETUP_EXACT)}
		if c.live || c.in_fd != -1 || c.out_fd != -1 {fixture_done(c, &p, SETUP_LEAKED)}
		for fd in 3 ..< 16 {
			if posix.fcntl(posix.FD(fd), .GETFD) != -1 {fixture_done(c, &p, SETUP_LEAKED)}
		}
		fixture_done(c, &p, SETUP_REFUSED)
	}
	return fixture_exit(pid)
}

@(private = "file")
spawn_argv :: proc(argv: ^Gf_Argv, script: string) -> bool {
	argv^ = {}
	return gf_argv_push(argv, "/bin/sh") && gf_argv_push(argv, "-c") && gf_argv_push(argv, script)
}

@(test)
a_git_child_execs_with_its_streams_mapped :: proc(t: ^testing.T) {
	fr.native_ignore_sigpipe()
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil) {return}
	defer free(c)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-gf-setup-XXXXXX")
	witness: [posix.PATH_MAX + 8]u8
	n := copy(witness[:], root)
	copy(witness[n:], "/ran")
	path := cstring(&witness[0])
	defer {
		posix.unlink(path)
		posix.rmdir(cstring(&tmpl[0]))
	}
	// The witness shows the exec. stderr must take a write and keep it away from
	// the captured stream.
	script_buf: [posix.PATH_MAX + 128]u8
	script := fmt.bprintf(script_buf[:], ": >'%s'; read x || x=eof; echo lost >&2 && printf 'out:%%s' \"$x\"", path)
	argv: Gf_Argv
	if !testing.expect(t, spawn_argv(&argv, script)) {return}
	for want_stdin in ([2]bool{false, true}) {
		want := "out:in" if want_stdin else "out:eof"
		closed_rows := [?]bit_set[0 ..< 3]{{}, {0}, {1}, {2}, {0, 1}, {0, 1, 2}}
		for closed in closed_rows {
			posix.unlink(path)
			code := closed_slots_fixture(c, &argv, want_stdin, closed, want)
			testing.expectf(t, code == SETUP_EXACT, "stdin %v closed %v: %d", want_stdin, closed, code)
			testing.expectf(t, posix.access(path, {}) == .OK, "stdin %v closed %v: no exec", want_stdin, closed)
		}
	}
	// Pipe ends above 255: a copy of the input writer left in the child would
	// keep its read from ending.
	for want_stdin in ([2]bool{false, true}) {
		want := "out:in" if want_stdin else "out:eof"
		posix.unlink(path)
		code := closed_slots_fixture(c, &argv, want_stdin, {}, want, 300)
		testing.expectf(t, code == SETUP_EXACT, "stdin %v above 255: %d", want_stdin, code)
	}
	// With descriptors 0 to 2 open, a limit of 4 fails the first pipe and 6 the
	// second. Neither execs.
	for limit in ([2]int{4, 6}) {
		posix.unlink(path)
		code := refused_fixture(c, &argv, limit)
		testing.expectf(t, code == SETUP_REFUSED, "limit %d: %d", limit, code)
		testing.expectf(t, posix.access(path, {}) != .OK, "limit %d: exec ran", limit)
	}
	missing: Gf_Argv
	testing.expect(t, gf_argv_push(&missing, "/var/empty/no-such-binary"))
	code := refused_fixture(c, &missing, 0)
	testing.expectf(t, code == SETUP_REFUSED, "no executable: %d", code)
}

@(private = "file")
Writer_Look :: enum {Eof, Held, Unclear}

// End of file, a writer that stayed silent for ms, or nothing learned.
@(private = "file")
writer_look :: proc(fd: posix.FD, ms: int) -> Writer_Look {
	pfd := [1]posix.pollfd{{fd = fd, events = {.IN}}}
	for _ in 0 ..< 16 {
		ready := posix.poll(raw_data(pfd[:]), 1, libc.int(ms))
		if ready < 0 {
			if posix.errno() != .EINTR {return .Unclear}
			continue
		}
		if ready == 0 {return .Held}
		byte_buf: [1]u8
		return .Eof if posix.read(fd, raw_data(byte_buf[:]), 1) == 0 else .Unclear
	}
	return .Unclear
}

// The fixture holds a writer at 900 that does not close on exec and lowers its
// limit below it. Once the child answered and a poll found it running, the
// fixture closes its own writer: end of file then proves the child holds none.
// `keep` is the control, where the fixture keeps its writer and the same look
// reports it.
@(private = "file")
high_writer_fixture :: proc(c: ^Gf_Child, argv: ^Gf_Argv, want_stdin, keep: bool, probe := Reap_Probe{}) -> int {
	pid := posix.fork()
	if pid < 0 {return -1}
	if pid == 0 {
		fixture_table()
		fds: [2]posix.FD
		if posix.pipe(&fds) != .OK {posix._exit(13)}
		if posix.dup2(fds[1], HIGH_WRITER) != HIGH_WRITER {posix._exit(14)}
		posix.close(fds[1])
		if !soft_limit(64) {posix._exit(15)}
		p := probe
		watch(c, &p)
		if !gf_spawn(c, argv, want_stdin) {fixture_done(c, &p, SETUP_REFUSED)}
		if !gf_expect(c, "up\n") {fixture_done(c, &p, SETUP_HANDSHAKE)}
		if !keep {posix.close(HIGH_WRITER)}
		look := writer_look(fds[0], 500 if keep else 5000)
		// Only a running child is a witness. A collected pid is never signalled.
		status: i32
		seen := Gf_Waited.Interrupted
		for _ in 0 ..< GF_WAIT_FAILURES {
			seen = gf_wait_once(c, &status, true)
			if seen != .Interrupted {break}
		}
		switch seen {
		case .Running:
		case .Reaped, .Gone:
			gf_close_pipes(c)
			fixture_done(c, &p, SETUP_COLLECTED if p.kills == 0 && p.waits == 1 else SETUP_UNCLEAN)
		case .Interrupted, .Failed:
			fixture_done(c, &p, SETUP_UNSURE)
		}
		switch look {
		case .Eof:
			fixture_done(c, &p, SETUP_EXACT)
		case .Held:
			fixture_done(c, &p, SETUP_HELD)
		case .Unclear:
			fixture_done(c, &p, SETUP_LOOK)
		}
	}
	return fixture_exit(pid)
}

@(test)
a_git_child_inherits_no_high_descriptor :: proc(t: ^testing.T) {
	fr.native_ignore_sigpipe()
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil) {return}
	defer free(c)
	for want_stdin in ([2]bool{false, true}) {
		// Stays alive after the handshake in both stdin modes.
		argv: Gf_Argv
		script := "echo up; read x" if want_stdin else "echo up; exec /bin/sleep 30"
		if !testing.expect(t, spawn_argv(&argv, script)) {return}
		code := high_writer_fixture(c, &argv, want_stdin, false)
		testing.expectf(t, code == SETUP_EXACT, "stdin %v: %d", want_stdin, code)
		code = high_writer_fixture(c, &argv, want_stdin, true)
		testing.expectf(t, code == SETUP_HELD, "control, stdin %v: %d", want_stdin, code)
	}
}

// Every way a fixture can fail after its launch. Each reports its own reason,
// and SETUP_UNCLEAN instead if a child or a pipe stayed, the reap count was not
// one or anything was signalled after it.
@(test)
a_failed_git_fixture_releases_its_child_exactly_once :: proc(t: ^testing.T) {
	fr.native_ignore_sigpipe()
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil) {return}
	defer free(c)
	STAYS :: "echo up; exec /bin/sleep 30"
	WRONG :: "echo no; exec /bin/sleep 30"
	Row :: struct {
		name, script: string,
		probe:        Reap_Probe,
		code:         int,
	}
	rows := [?]Row{
		{"collected after the handshake", "echo up", {block = true}, SETUP_COLLECTED},
		{"taken by another waiter", "echo up", {failures = 1, failure = .ECHILD, taken = true}, SETUP_COLLECTED},
		{"inconclusive liveness", STAYS, {failures = 1, failure = .EINVAL}, SETUP_UNSURE},
		{"bad handshake", WRONG, {}, SETUP_HANDSHAKE},
		{"bad handshake, a failed cleanup phase", WRONG, {failures = GF_WAIT_FAILURES, failure = .EINVAL}, SETUP_HANDSHAKE},
	}
	for row in rows {
		argv: Gf_Argv
		if !testing.expect(t, spawn_argv(&argv, row.script)) {return}
		code := high_writer_fixture(c, &argv, false, false, row.probe)
		testing.expectf(t, code == row.code, "%s: %d", row.name, code)
	}
	argv: Gf_Argv
	if !testing.expect(t, spawn_argv(&argv, "exec /bin/sleep 30")) {return}
	probes := [2]Reap_Probe{{}, {failures = GF_WAIT_FAILURES, failure = .EINVAL}}
	for probe in probes {
		code := refused_fixture(c, &argv, 0, probe)
		testing.expectf(t, code == SETUP_EXACT, "unexpected launch: %d", code)
	}
}

// With descriptors 0 to 2 open and `first` the lowest free one, the launch's two
// pipes take first to first+3. `leak` keeps a second writer of the input pipe
// in the fixture.
@(private = "file")
placement_fixture :: proc(c: ^Gf_Child, argv: ^Gf_Argv, first: int, want_stdin, leak: bool, want: string) -> int {
	pid := posix.fork()
	if pid < 0 {return -1}
	if pid == 0 {
		fixture_table()
		for fd in 3 ..< first {
			if posix.dup2(0, posix.FD(fd)) != posix.FD(fd) {posix._exit(14)}
		}
		p: Reap_Probe
		watch(c, &p)
		if !gf_spawn(c, argv, want_stdin) {fixture_done(c, &p, SETUP_REFUSED)}
		// The parent ends show that the placement is the intended one.
		if int(c.out_fd) != first + 2 || (want_stdin && int(c.in_fd) != first + 1) {fixture_done(c, &p, 15)}
		if leak {
			if posix.dup(posix.FD(c.in_fd)) < 0 {fixture_done(c, &p, 16)}
			c.budget_ms = 2000
		}
		if want_stdin {
			_ = gf_send(c, "in\n")
		}
		if !gf_child_finish(c) {fixture_done(c, &p, SETUP_UNFINISHED)}
		out := string(c.buf[:c.n])
		if strings.contains(out, "held:") {fixture_done(c, &p, SETUP_HELD)}
		fixture_done(c, &p, SETUP_EXACT if out == want else 2)
	}
	return fixture_exit(pid)
}

// Lists which of the four launch numbers the executed child holds, then reads
// its line and one more, which only end of file ends. bash, for redirections of
// numbers above 9 in the control.
@(private = "file")
placement_argv :: proc(argv: ^Gf_Argv, buf: []u8, first: int, extra: bool) -> bool {
	opened_buf: [32]u8
	opened := fmt.bprintf(opened_buf[:], "exec %d</dev/null; ", first + 3) if extra else ""
	script := fmt.bprintf(
		buf,
		"%sp=''; for fd in %d %d %d %d; do [ -e /dev/fd/$fd ] && p=\"$p held:$fd\"; done; read x || x=eof; read y && x=more; printf 'out:%%s%%s' \"$x\" \"$p\"",
		opened, first, first + 1, first + 2, first + 3,
	)
	argv^ = {}
	return gf_argv_push(argv, "/bin/bash") && gf_argv_push(argv, "-c") && gf_argv_push(argv, script)
}

// Both launch pipes across 255 and 256, then wholly above 255.
@(test)
a_git_child_holds_no_surplus_stream_end :: proc(t: ^testing.T) {
	fr.native_ignore_sigpipe()
	c, err := new(Gf_Child)
	if !testing.expect(t, err == nil) {return}
	defer free(c)
	for first in ([2]int{254, 300}) {
		for want_stdin in ([2]bool{false, true}) {
			want := "out:in" if want_stdin else "out:eof"
			buf: [512]u8
			argv: Gf_Argv
			if !testing.expect(t, placement_argv(&argv, buf[:], first, false)) {return}
			code := placement_fixture(c, &argv, first, want_stdin, false, want)
			testing.expectf(t, code == SETUP_EXACT, "stdin %v from %d: %d", want_stdin, first, code)
			if want_stdin {
				code = placement_fixture(c, &argv, first, true, true, want)
				testing.expectf(t, code == SETUP_UNFINISHED, "leaked writer from %d: %d", first, code)
			}
			// The same probe reports a descriptor that is open.
			if !testing.expect(t, placement_argv(&argv, buf[:], first, true)) {return}
			code = placement_fixture(c, &argv, first, want_stdin, false, want)
			testing.expectf(t, code == SETUP_HELD, "extra, stdin %v from %d: %d", want_stdin, first, code)
		}
	}
}
