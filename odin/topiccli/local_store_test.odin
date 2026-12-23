#+build darwin
#+test
package topiccli

// Successful local commands against a real private store, so the bad memory and
// leak checks of the test runner cover them. The trusted lookups are fixtures.

import store "../topics/store"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
Fixture_Store :: struct {
	path: cstring,
}

@(private = "file")
fixture_open :: proc(data: rawptr) -> (fd: i32, ok: bool) {
	f := (^Fixture_Store)(data)
	fd = i32(posix.open(f.path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	return fd, fd >= 0
}

@(private = "file")
fixture_root :: proc(data: rawptr, path: string, out: []u8) -> (n: int, ok: bool) {
	return copy(out, "/synthetic/repo"), path == "child"
}

// Run one command and require success, no diagnostics and the exact output.
@(private = "file")
expect_output :: proc(t: ^testing.T, host: Host, args: []string, want: string, loc := #caller_location) {
	out, err: [2]posix.FD
	if posix.pipe(&out) != .OK {testing.fail_now(t, "pipe", loc)}
	defer posix.close(out[0])
	if posix.pipe(&err) != .OK {testing.fail_now(t, "pipe", loc)}
	defer posix.close(err[0])
	o := run_host(args, Streams{out_fd = i32(out[1]), err_fd = i32(err[1])}, trusted_clock(), host)
	posix.close(out[1])
	posix.close(err[1])
	testing.expectf(t, o.code == 0, "%v gave %v", args, o.reason, loc = loc)
	// Every expected output is far below the pipe capacity.
	got, diagnostics: [2048]u8
	n := posix.read(out[0], raw_data(got[:]), len(got))
	testing.expectf(t, string(got[:max(n, 0)]) == want, "%v wrote %q", args, string(got[:max(n, 0)]), loc = loc)
	testing.expect_value(t, posix.read(err[0], raw_data(diagnostics[:]), len(diagnostics)), 0, loc = loc)
}

@(test)
local_commands_succeed_on_a_private_store_without_leaks :: proc(t: ^testing.T) {
	base := posix.getenv("TMPDIR")
	if base == nil {testing.fail_now(t, "TMPDIR is not set")}
	buf: [1024]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/topic-local.XXXXXX", string(base)))
	if posix.mkdtemp(raw_data(buf[:])) == nil {testing.fail_now(t, "cannot create the private store directory")}
	fixture := Fixture_Store{strings.clone_to_cstring(string(buf[:n]), context.temp_allocator)}
	defer {
		posix.unlink(fmt.ctprintf("%s/%s", fixture.path, store.IMAGE_NAME))
		posix.rmdir(fixture.path)
	}
	host := Host{data = &fixture, open_default = fixture_open, repository_root = fixture_root}

	// Joined, not formatted: braces are directives to the format procedures.
	HEAD_TEXT :: `{"id":"topic:work","kind":{"GitRepo":{"root_path":"/synthetic/repo","default_remote":null,"sync_mode":"`
	TAIL_TEXT :: `"}},"delegatable_tags":[],"allow_delegate_nodes":null,"preferred_workflows":[]}` + "\n"
	expect_output(t, host, {"create", "work", "--repo", "child"}, "topic:work\n")
	expect_output(t, host, {"show", "work"}, HEAD_TEXT + "GitBundleDelta" + TAIL_TEXT)
	expect_output(t, host, {"set-policy", "work", "--sync-mode", "presynced"}, "")
	expect_output(t, host, {"show", "topic:work"}, HEAD_TEXT + "PreSyncedCheckout" + TAIL_TEXT)
	expect_output(t, host, {"list", "--output", "text"}, "topic:general\ntopic:work\n")
}
