#+build darwin
#+test
package runhost

import "core:sys/posix"
import "core:testing"
import "core:time"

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
	got := posix.waitpid(pid, status, {.NOHANG} if poll else {})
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
	p.interrupts = p.after_kill
	_ = posix.kill(pid, .SIGKILL)
}

@(private = "file")
shell :: proc(t: ^testing.T, c: ^Gf_Child, script: string, p: ^Reap_Probe, budget_ms: int) -> bool {
	argv: Gf_Argv
	pushed := gf_argv_push(&argv, "/bin/sh") && gf_argv_push(&argv, "-c") && gf_argv_push(&argv, script)
	if !testing.expect(t, pushed && gf_spawn(c, &argv, false)) {return false}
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
	if !testing.expect(t, err == nil) {return}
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
