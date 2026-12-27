#+test
#+build darwin
package runhost

// A git-finalize command whose session does not release after its result is
// printed. Each case uses its own private store and local repository.

import gf "../gitfinalize"
import fr "../flowrun"
import st "../runstore"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
GR_REF :: "refs/heads/noko-finalize/job"

@(private = "file")
Gr_Ctx :: struct {
	cap:   Cap2,
	plan:  string, // what every snapshot returns
	out:   [2048]u8, // the JSON lines of one command
	out_n: int,
	lines: int,
	gits:  int, // reaped git children
	count: st.Release_Count,
}

@(private = "file")
Gr_Repo :: struct {
	store, repo, revision, digest, p, c: string,
	a: mem.Allocator,
}

@(private = "file")
gr_line :: proc(ctx: rawptr, line: string) -> bool {
	x := (^Gr_Ctx)(ctx)
	if len(line) > len(x.out)-x.out_n {return false}
	x.out_n += copy(x.out[x.out_n:], line)
	x.lines += 1
	return true
}

@(private = "file")
gr_wait :: proc(ctx: rawptr, pid: posix.pid_t, status: ^i32, poll: bool) -> (posix.pid_t, posix.Errno) {
	got := posix.waitpid(pid, status, {.NOHANG} if poll else {})
	if got == pid {(^Gr_Ctx)(ctx).gits += 1}
	return got, posix.errno() if got < 0 else .NONE
}

@(private = "file")
gr_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	text := (^Gr_Ctx)(ctx).plan
	buf, err := make([]u8, len(text), a)
	if err != nil {return {status = .Out_Of_Memory}}
	copy(buf, text)
	return {status = .Ok, bytes = buf, backing = buf}
}

@(private = "file")
gr_write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	return cap2_write(&(^Gr_Ctx)(ctx).cap, stream, data)
}

@(private = "file")
gr_allocated :: proc(t: ^testing.T, ready: bool, probe: ^Fixture_Alloc) -> bool {
	if probe != nil && probe.calls == probe.fail_at {return ready}
	return testing.expect(t, ready, "git fixture allocation")
}

// One git command in repo. Its standard input is empty. The caller owns any
// nonempty output, allocated before the child's buffer goes away.
@(private = "file")
gr_git :: proc(t: ^testing.T, repo: string, a: mem.Allocator, probe: ^Fixture_Alloc, args: ..string) -> (string, bool) {
	argv: Gf_Argv
	pushed := gf_argv_push(&argv, "/usr/bin/git") && gf_argv_push(&argv, "-C") && gf_argv_push(&argv, repo) &&
	gf_argv_push(&argv, "-c") && gf_argv_push(&argv, "user.name=t") &&
	gf_argv_push(&argv, "-c") && gf_argv_push(&argv, "user.email=t@example.invalid")
	for arg in args {pushed = pushed && gf_argv_push(&argv, arg)}
	if !pushed {return "", false}
	child, err := new(Gf_Child, a)
	if !gr_allocated(t, err == nil && child != nil, probe) {return "", false}
	defer gf_child_free(&child, a)
	if !testing.expect(t, gf_run(child, &argv)) {return "", false}
	text := strings.trim_right(string(child.buf[:child.n]), "\n")
	if len(text) == 0 {return "", true}
	saved, copy_err := strings.clone(text, a)
	if !gr_allocated(t, copy_err == nil && len(saved) == len(text), probe) {return "", false}
	return saved, true
}

@(private = "file")
gr_free :: proc(f: ^Gr_Repo) {
	for text in ([6]string{f.digest, f.revision, f.c, f.p, f.repo, f.store}) {
		if len(text) > 0 {delete(text, f.a)}
	}
	f^ = {}
}

@(private = "file")
gr_release :: proc(t: ^testing.T, f: ^Gr_Repo) {
	if len(f.store) > len("/store") {
		base := f.store[:len(f.store)-len("/store")]
		testing.expect(t, os.remove_all(base) == nil)
	}
	gr_free(f)
}

// A repository whose branch sits at p, and a succeeded run 7 whose sink names
// the move to its child c.
@(private = "file")
gr_fixture :: proc(t: ^testing.T, x: ^Gr_Ctx, probe: ^Fixture_Alloc = nil) -> (result: Gr_Repo, ok: bool) {
	a := context.allocator
	if probe != nil {a = {fixture_allocate, probe}}
	f := Gr_Repo{a = a}
	buf, work_path: [posix.PATH_MAX+1]u8
	base := fixture_store(t, &buf, "/rh-gr-XXXXXX")
	published := false
	defer if !published {
		gr_free(&f)
		testing.expect(t, os.remove_all(base) == nil)
		testing.expect_value(t, cr_open_under(base), 0)
	}
	err: mem.Allocator_Error
	for suffix, i in ([2]string{"/store", "/repo"}) {
		text, path, valid := fixture_path(work_path[:], base, suffix)
		testing.expect(t, valid) or_return
		saved, alloc_err := strings.clone(text, a)
		gr_allocated(t, alloc_err == nil && len(saved) == len(text), probe) or_return
		if i == 0 {f.store = saved} else {f.repo = saved}
		testing.expect(t, posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK) or_return
	}
	initialized := gr_git(t, f.repo, a, probe, "init", "-q", "--initial-branch=main") or_return
	defer delete(initialized, a)
	tree := gr_git(t, f.repo, a, probe, "mktree") or_return
	defer delete(tree, a)
	testing.expect(t, len(tree) > 0) or_return
	f.p = gr_git(t, f.repo, a, probe, "commit-tree", tree, "-m", "base") or_return
	testing.expect(t, len(f.p) > 0) or_return
	f.c = gr_git(t, f.repo, a, probe, "commit-tree", tree, "-p", f.p, "-m", "child") or_return
	testing.expect(t, len(f.p) == len(f.c)) or_return
	updated := gr_git(t, f.repo, a, probe, "update-ref", GR_REF, f.p) or_return
	defer delete(updated, a)
	for suffix, i in ([2]string{"/.git", "/.git/config"}) {
		_, path, valid := fixture_path(work_path[:], f.repo, suffix)
		testing.expect(t, valid) or_return
		mode := u16(0o700) if i == 0 else u16(0o600)
		testing.expect(t, posix.chmod(path, transmute(posix.mode_t)mode) == .OK) or_return
	}

	pinned: Gf_Repo
	testing.expect(t, gf_pin_repo(f.repo, &pinned)) or_return
	workspace: [64]u8
	workspace_n := hex_lower(workspace[:], pinned.w[:])
	gf_repo_close(&pinned)
	testing.expect_value(t, workspace_n, len(workspace)) or_return
	plan: [1024]u8
	x.plan = fmt.bprintf(plan[:],
		`{{"format":"noko-local-v1","id":"gf","entryStepId":"start","nodes":[{{"id":"seed","kind":"literal","text":"%s %s %s %s %s"}}],"steps":[{{"id":"start","nodeId":"seed"}}],"transitions":[]}}`,
		gf.SINK_MAGIC, string(workspace[:]), GR_REF, f.p, f.c,
	)
	defer x.plan = ""
	testing.expect(t, len(x.plan) > 0 && len(x.plan) < len(plan) && strings.has_suffix(x.plan, `"transitions":[]}`)) or_return
	req, kind := parse_request("run", {"--store", f.store, "--run-id", "7", "wf.json"})
	testing.expect_value(t, kind, Parse_Kind.Ok) or_return
	platform := Platform{
		ctx = x, write = gr_write, snapshot = gr_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
	}
	report, report_err := new(Report, a)
	gr_allocated(t, report_err == nil && report != nil, probe) or_return
	defer free(report, a)
	testing.expect_value(t, execute(req, platform, context.allocator, report), 0) or_return
	receipt, reason := session_read(f.store, 7)
	testing.expect_value(t, reason, st.Reason.None) or_return
	digest: [64]u8
	chain := receipt.chain
	testing.expect_value(t, hex_lower(digest[:], chain[:]), len(digest)) or_return
	revision_buf: [21]u8
	revision := fmt.bprintf(revision_buf[:], "%d", receipt.revision)
	testing.expect(t, receipt.revision > 0 && len(revision) > 0 && len(revision) < len(revision_buf)) or_return
	f.revision, err = strings.clone(revision, a)
	gr_allocated(t, err == nil && len(f.revision) == len(revision), probe) or_return
	f.digest, err = strings.clone(string(digest[:]), a)
	gr_allocated(t, err == nil && len(f.digest) == len(digest), probe) or_return
	published = true
	return f, true
}

@(private = "file")
gr_command :: proc(x: ^Gr_Ctx, f: Gr_Repo, status: bool, fail_at: int) -> int {
	x.out_n, x.lines, x.gits, x.count = 0, 0, 0, {fail_at = fail_at}
	seams := Gf_Command_Seams{
		release = {count = &x.count}, child = {wait = gr_wait, ctx = x}, write = gr_line, ctx = x,
	}
	if status {
		return git_finalize_command({"status", "--store", f.store, "--run-id", "7", "--revision", f.revision, "--digest", f.digest}, seams)
	}
	return git_finalize_command({
		"--store", f.store, "--run-id", "7", "--revision", f.revision, "--digest", f.digest,
		"--authorize-local-repo", f.repo, "--ref", GR_REF, "--predecessor", f.p, "--commit", f.c,
	}, seams)
}

@(private = "file")
gr_out :: proc(x: ^Gr_Ctx) -> string {return string(x.out[:x.out_n])}

// Bounded cursor over the canonical single-row contract, using fixture fields.
@(private = "file")
gr_take :: proc(row: ^string, token: string) -> bool {
	if !strings.has_prefix(row^, token) {return false}
	row^ = row^[len(token):]
	return true
}

@(private = "file")
gr_row_matches :: proc(row: string, callbacks: int, f: Gr_Repo, phase: string) -> bool {
	left := row
	if callbacks != 1 ||
	   !gr_take(&left, "{\"gitFinalize\":{\"runId\":\"7\",\"revision\":\"") ||
	   !gr_take(&left, f.revision) || !gr_take(&left, "\",\"digest\":\"") ||
	   !gr_take(&left, f.digest) || !gr_take(&left, "\",\"phase\":\"") ||
	   !gr_take(&left, phase) || !gr_take(&left, "\"") {return false}
	if phase == "done" &&
	   (!gr_take(&left, ",\"ref\":\"" + GR_REF + "\",\"predecessor\":\"") ||
	    !gr_take(&left, f.p) || !gr_take(&left, "\",\"commit\":\"") ||
	    !gr_take(&left, f.c) || !gr_take(&left, "\"")) {return false}
	return left == "}}\n"
}

@(private = "file")
gr_expect_row :: proc(t: ^testing.T, x: ^Gr_Ctx, f: Gr_Repo, phase: string) -> bool {
	return testing.expectf(t, gr_row_matches(gr_out(x), x.lines, f, phase),
		"expected one complete run 7 %s row, got %d callbacks and %q", phase, x.lines, gr_out(x))
}

// The last four releases are the owner lock, the owner root, the host and the
// root of the session.
@(private = "file")
gr_fault_status :: proc(t: ^testing.T, x: ^Gr_Ctx, f: Gr_Repo, phase: string) {
	if !testing.expect_value(t, gr_command(x, f, true, 0), 0) {return}
	releases := x.count.calls
	clean, err := strings.clone(gr_out(x))
	if !testing.expect(t, err == nil && len(clean) == x.out_n) {return}
	defer delete(clean)
	if !gr_expect_row(t, x, f, phase) {return}
	if !testing.expect(t, releases >= 4) {return}
	for k in releases - 3 ..= releases {
		testing.expectf(t, gr_command(x, f, true, k) == 1, "release %d exits zero", k)
		testing.expect_value(t, gr_out(x), clean)
		gr_expect_row(t, x, f, phase)
		testing.expect_value(t, x.count.calls, releases)
	}
}

@(test)
git_status_reports_a_failed_release_beside_its_row :: proc(t: ^testing.T) {
	x, err := new(Gr_Ctx)
	if !testing.expect(t, err == nil && x != nil) {return}
	defer free(x)
	argv_probe := Fixture_Alloc{backing = context.allocator, fail_at = 1}
	bad_arg: [1]u8 // embedded NUL cannot be pushed into the child argv
	text, started := gr_git(t, "/unused", {fixture_allocate, &argv_probe}, &argv_probe, string(bad_arg[:]))
	testing.expect(t, !started && text == "" && argv_probe.calls == 0 && argv_probe.live == 0)

	clean_probe := Fixture_Alloc{backing = context.allocator}
	measured, measured_ok := gr_fixture(t, x, &clean_probe)
	if !testing.expect(t, measured_ok) {return}
	gr_release(t, &measured)
	testing.expect(t, clean_probe.live == 0 && clean_probe.bad == 0)
	if !testing.expect_value(t, clean_probe.calls, 13) {return}
	for at in 1..=clean_probe.calls+1 {
		probe := Fixture_Alloc{backing = context.allocator, fail_at = at}
		candidate, made := gr_fixture(t, x, &probe)
		testing.expect_value(t, made, at > clean_probe.calls)
		if made {gr_release(t, &candidate)}
		testing.expect(t, x.plan == "" && x.count.fail_at == 0 && x.count.calls == 0)
		testing.expect(t, probe.live == 0 && probe.bad == 0)
		testing.expect_value(t, probe.calls, min(at, clean_probe.calls))
	}

	f, ok := gr_fixture(t, x)
	if !testing.expect(t, ok) {return}
	defer gr_release(t, &f)
	gr_fault_status(t, x, f, "absent")
	if !testing.expect_value(t, gr_command(x, f, false, 0), 0) {return}
	gr_expect_row(t, x, f, "done")
	gr_fault_status(t, x, f, "done")
}

@(test)
a_failed_release_after_finalization_keeps_the_ref_and_exits_nonzero :: proc(t: ^testing.T) {
	x, err := new(Gr_Ctx)
	if !testing.expect(t, err == nil && x != nil) {return}
	defer free(x)
	f, ok := gr_fixture(t, x)
	if !testing.expect(t, ok) {return}
	defer gr_release(t, &f)
	if !testing.expect_value(t, gr_command(x, f, false, 0), 0) {return}
	releases, gits := x.count.calls, x.gits
	if !gr_expect_row(t, x, f, "done") {return}
	testing.expect(t, gits > 0)
	row := gr_out(x)
	testing.expect(t, !gr_row_matches(row, 2, f, "done"), "second callback")
	editing: [2048]u8
	phase_end := strings.index(row, ",\"ref\":")
	if !testing.expect(t, phase_end > 0 && len(row) <= len(editing)/2) {return}
	copy(editing[:], row)
	editing[len("{\"gitFinalize\":{\"runId\":\"")] = '8'
	testing.expect(t, !gr_row_matches(string(editing[:len(row)]), 1, f, "done"), "wrong run id")
	commit_field :: ",\"commit\":\""
	commit_at := strings.index(row, commit_field)
	if !testing.expect(t, commit_at >= 0 && commit_at + len(commit_field) + len(f.p) <= len(row)) {return}
	copy(editing[:], row)
	copy(editing[commit_at+len(commit_field):], f.p)
	testing.expect(t, !gr_row_matches(string(editing[:len(row)]), 1, f, "done"), "wrong action commit")
	testing.expect(t, !gr_row_matches(row[:phase_end], 1, f, "done"), "truncated after phase")
	copy(editing[:], row)
	copy(editing[len(row):], row)
	testing.expect(t, !gr_row_matches(string(editing[:2*len(row)]), 1, f, "done"), "second row in one callback")
	if !testing.expect(t, releases >= 4) {return}
	for k in releases - 3 ..= releases {
		g, made := gr_fixture(t, x)
		if !testing.expect(t, made) {return}
		defer gr_release(t, &g)
		testing.expectf(t, gr_command(x, g, false, k) == 1, "release %d exits zero", k)
		gr_expect_row(t, x, g, "done")
		testing.expect(t, x.count.calls == releases && x.gits == gits)
		tip, read := gr_git(t, g.repo, context.allocator, nil, "rev-parse", GR_REF)
		defer delete(tip)
		testing.expect(t, read && tip == g.c)
		// The record is done: a repeat only reports it.
		testing.expect_value(t, gr_command(x, g, false, 0), 0)
		gr_expect_row(t, x, g, "done")
		testing.expect(t, x.gits < gits)
	}
}
