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
	store, repo, revision, digest, p, c: string, // from the temporary allocator
}

@(private = "file")
gr_line :: proc(ctx: rawptr, line: string) -> bool {
	x := (^Gr_Ctx)(ctx)
	x.lines += 1
	x.out_n += copy(x.out[x.out_n:], line)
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

// One git command in repo. Its standard input is empty.
@(private = "file")
gr_git :: proc(t: ^testing.T, repo: string, args: ..string) -> (out: string, ok: bool) {
	argv: Gf_Argv
	pushed := gf_argv_push(&argv, GF_GIT) && gf_argv_push(&argv, "-C") && gf_argv_push(&argv, repo) &&
		gf_argv_push(&argv, "-c") && gf_argv_push(&argv, "user.name=t") &&
		gf_argv_push(&argv, "-c") && gf_argv_push(&argv, "user.email=t@example.invalid")
	for arg in args {pushed = pushed && gf_argv_push(&argv, arg)}
	child, err := new(Gf_Child)
	if !testing.expect(t, pushed && err == nil) {return "", false}
	defer gf_child_free(&child, context.allocator)
	if !testing.expect(t, gf_run(child, &argv)) {return "", false}
	text := strings.trim_right(string(child.buf[:child.n]), "\n")
	return strings.clone(text, context.temp_allocator), true
}

// A repository whose branch sits at p, and a succeeded run 7 whose sink names
// the move to its child c.
@(private = "file")
gr_fixture :: proc(t: ^testing.T, x: ^Gr_Ctx) -> (f: Gr_Repo, ok: bool) {
	buf: [posix.PATH_MAX + 1]u8
	base := fixture_store(t, &buf, "/rh-gr-XXXXXX")
	f.store = fmt.aprintf("%s/store", base, allocator = context.temp_allocator)
	f.repo = fmt.aprintf("%s/repo", base, allocator = context.temp_allocator)
	for dir in ([2]string{f.store, f.repo}) {
		path := strings.clone_to_cstring(dir, context.temp_allocator)
		testing.expect(t, posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK) or_return
	}
	gr_git(t, f.repo, "init", "-q", "--initial-branch=main") or_return
	tree := gr_git(t, f.repo, "mktree") or_return
	f.p = gr_git(t, f.repo, "commit-tree", tree, "-m", "base") or_return
	f.c = gr_git(t, f.repo, "commit-tree", tree, "-p", f.p, "-m", "child") or_return
	gr_git(t, f.repo, "update-ref", GR_REF, f.p) or_return
	git_dir := strings.clone_to_cstring(fmt.tprintf("%s/.git", f.repo), context.temp_allocator)
	config := strings.clone_to_cstring(fmt.tprintf("%s/.git/config", f.repo), context.temp_allocator)
	testing.expect(t, posix.chmod(git_dir, transmute(posix.mode_t)u16(0o700)) == .OK) or_return
	testing.expect(t, posix.chmod(config, transmute(posix.mode_t)u16(0o600)) == .OK) or_return

	pinned: Gf_Repo
	testing.expect(t, gf_pin_repo(f.repo, &pinned)) or_return
	workspace: [64]u8
	_ = hex_lower(workspace[:], pinned.w[:])
	gf_repo_close(&pinned)
	x.plan = fmt.aprintf(
		`{{"format":"noko-local-v1","id":"gf","entryStepId":"start","nodes":[{{"id":"seed","kind":"literal","text":"%s %s %s %s %s"}}],"steps":[{{"id":"start","nodeId":"seed"}}],"transitions":[]}}`,
		gf.SINK_MAGIC, string(workspace[:]), GR_REF, f.p, f.c, allocator = context.temp_allocator,
	)
	req, kind := parse_request("run", {"--store", f.store, "--run-id", "7", "wf.json"})
	testing.expect_value(t, kind, Parse_Kind.Ok) or_return
	platform := Platform{
		ctx = x, write = gr_write, snapshot = gr_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
	}
	report := new(Report, context.temp_allocator)
	testing.expect_value(t, execute(req, platform, context.allocator, report), 0) or_return
	receipt, reason := session_read(f.store, 7)
	testing.expect_value(t, reason, st.Reason.None) or_return
	digest: [64]u8
	chain := receipt.chain
	_ = hex_lower(digest[:], chain[:])
	f.revision = fmt.aprintf("%d", receipt.revision, allocator = context.temp_allocator)
	f.digest = strings.clone(string(digest[:]), context.temp_allocator)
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

// The last four releases are the owner lock, the owner root, the host and the
// root of the session.
@(private = "file")
gr_fault_status :: proc(t: ^testing.T, x: ^Gr_Ctx, f: Gr_Repo, phase: string) {
	testing.expect_value(t, gr_command(x, f, true, 0), 0)
	releases := x.count.calls
	clean := strings.clone(gr_out(x), context.temp_allocator)
	testing.expect(t, x.lines == 1 && strings.contains(clean, phase))
	if !testing.expect(t, releases >= 4) {return}
	for k in releases - 3 ..= releases {
		testing.expectf(t, gr_command(x, f, true, k) == 1, "release %d exits zero", k)
		testing.expect_value(t, gr_out(x), clean)
		testing.expect(t, x.lines == 1 && x.count.calls == releases)
	}
}

@(test)
git_status_reports_a_failed_release_beside_its_row :: proc(t: ^testing.T) {
	x := new(Gr_Ctx)
	defer free(x)
	f, ok := gr_fixture(t, x)
	if !ok {return}
	gr_fault_status(t, x, f, "\"phase\":\"absent\"")
	if !testing.expect_value(t, gr_command(x, f, false, 0), 0) {return}
	gr_fault_status(t, x, f, "\"phase\":\"done\"")
}

@(test)
a_failed_release_after_finalization_keeps_the_ref_and_exits_nonzero :: proc(t: ^testing.T) {
	x := new(Gr_Ctx)
	defer free(x)
	f, ok := gr_fixture(t, x)
	if !ok {return}
	testing.expect_value(t, gr_command(x, f, false, 0), 0)
	releases, gits := x.count.calls, x.gits
	testing.expect(t, x.lines == 1 && gits > 0 && strings.contains(gr_out(x), "\"phase\":\"done\""))
	if !testing.expect(t, releases >= 4) {return}
	for k in releases - 3 ..= releases {
		g, made := gr_fixture(t, x)
		if !made {return}
		testing.expectf(t, gr_command(x, g, false, k) == 1, "release %d exits zero", k)
		testing.expect(t, x.lines == 1 && strings.contains(gr_out(x), "\"phase\":\"done\""))
		testing.expect(t, x.count.calls == releases && x.gits == gits)
		tip, read := gr_git(t, g.repo, "rev-parse", GR_REF)
		testing.expect(t, read && tip == g.c)
		// The record is done: a repeat only reports it.
		testing.expect_value(t, gr_command(x, g, false, 0), 0)
		testing.expect(t, x.gits < gits && strings.contains(gr_out(x), "\"phase\":\"done\""))
	}
}
