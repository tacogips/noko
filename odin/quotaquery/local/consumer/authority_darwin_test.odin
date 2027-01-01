#+test
#+build darwin
package quota_local_consumer

import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:testing"
import q "../../../agentquota"
import lc "../../../localconfig"
import local ".."

@(private)
reject_frame :: proc(t: ^testing.T, f: Fixture, text: string, expected: q.Code, mode: local.Mode = .CLI) {
	table: local.Table
	fd := pipe_text(t, text)
	testing.expect_value(t, local.open(&table, {mode = mode, audience = "local", profile_dir = f.profiles, fd = fd}), expected)
	testing.expect(t, posix.fcntl(posix.FD(fd), .GETFD) < 0 && posix.errno() == .EBADF, "failed open settled the pipe")
	testing.expect_value(t, local.close(&table), q.Code.Ok)
	testing.expect(t, !file_exists(f.marker), "no bridge on grant rejection")
}

@(test)
local_frame_refuses_bad_scope_and_extra_data :: proc(t: ^testing.T) {
	f := make_fixture(t)
	defer cleanup_fixture(t, f)
	expiry := fresh_expiry(t)
	cli := header(f, "cli", "local", 0, 1)
	row := record(f, "default", 0, expiry)
	image := fmt.tprintf("%s%s", cli, row)
	reject_frame(t, f, image[:len(image)-1], .Malformed)
	reject_frame(t, f, fmt.tprintf("%s%s", image, image), .Malformed)
	reject_frame(t, f, fmt.tprintf("%s%s", header(f, "cli", "remote", 0, 1), row), .Denied)
	reject_frame(t, f, image, .Denied, .Serve)
	reject_frame(t, f, fmt.tprintf("%s%s", cli, record(f, "default", 1, expiry)), .Denied)
	reject_frame(t, f, fmt.tprintf("%s%s", cli, record(f, "ghost", 0, expiry)), .Denied)
	reject_frame(t, f, fmt.tprintf("%s%s", cli, record(f, "default", 0, expiry, "codex")), .Unsupported)
	reject_frame(t, f, fmt.tprintf("%s%s", header(f, "serve", "local", 0, 17), row), .Malformed, .Serve)
	two := header(f, "serve", "local", 0, 2)
	reject_frame(t, f, fmt.tprintf("%s%s%s", two, row, row), .Denied, .Serve)
	reject_frame(t, f, fmt.tprintf("%s%s%s", two, row, record(f, "default", 0, expiry, "gemini", "status", 43)), .Denied, .Serve)

	missing := f
	missing.executable = fmt.tprintf("%s/missing", f.root)
	now, ok := local.monotonic_ms()
	need(t, ok, "native monotonic clock")
	reject_frame(t, f, fmt.tprintf("%s%s", cli, record(missing, "default", 0, now)), .Expired_Grant)
	reject_frame(t, f, fmt.tprintf("%s%s", cli, record(missing, "default", 0, expiry)), .Unavailable)
}

@(test)
local_rejects_regular_fd_and_duplicate_role :: proc(t: ^testing.T) {
	f := make_fixture(t)
	defer cleanup_fixture(t, f)
	buf: [1024]u8
	file := posix.open(cstring_into(&buf, f.executable), {})
	need(t, file >= 3, "regular descriptor")
	table: local.Table
	options := local.Open_Options{mode = .CLI, audience = "local", profile_dir = f.profiles, fd = i32(file)}
	testing.expect_value(t, local.open(&table, options), q.Code.Denied)
	testing.expect(t, posix.fcntl(file, .GETFD) < 0 && posix.errno() == .EBADF)

	fds: [2]posix.FD
	need(t, posix.pipe(&fds) == .OK, "inherited pipe")
	defer posix.close(fds[0])
	defer posix.close(fds[1])
	alias := posix.dup(fds[0])
	need(t, alias >= 3, "duplicate grant read fd")
	reserved := [1]i32{i32(fds[0])}
	options.fd, options.reserved_fds = i32(alias), reserved[:]
	testing.expect_value(t, local.open(&table, options), q.Code.Denied)
	testing.expect(t, posix.fcntl(alias, .GETFD) < 0 && posix.errno() == .EBADF)
	testing.expect(t, posix.fcntl(fds[0], .GETFD) >= 0, "other descriptor role stays open")
	testing.expect(t, !file_exists(f.marker))
}

@(test)
local_bridge_symlink_replacement_blocks_pending_ticket :: proc(t: ^testing.T) {
	f := make_fixture(t)
	defer cleanup_fixture(t, f)
	table: local.Table
	open_cli(t, &table, f)
	defer testing.expect_value(t, local.close(&table), q.Code.Ok)
	poll := poll_muse(t, &table, "default")
	a, b: [1024]u8
	path := cstring_into(&a, f.executable)
	saved := cstring_into(&b, fmt.tprintf("%s/saved", f.root))
	need(t, posix.rename(path, saved) == 0 && posix.symlink(saved, path) == .OK, "swap bridge for a link to same inode")
	out := local.supervise(&table, poll)
	testing.expect_value(t, out.code, q.Code.Denied)
	testing.expect(t, !file_exists(f.marker))
	need(t, posix.unlink(path) == .OK && posix.rename(saved, path) == 0, "restore bridge")
	_, code := local.begin(&table, select_muse(t, "default"))
	testing.expect_value(t, code, q.Code.Denied)
}

@(private)
Fail_At :: struct {
	parent: mem.Allocator,
	at, seen: int,
}

@(private)
fail_at :: proc(raw: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	state := (^Fail_At)(raw)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		state.seen += 1
		if state.seen == state.at {return nil, .Out_Of_Memory}
	}
	return state.parent.procedure(state.parent.data, mode, size, alignment, old, old_size, loc)
}

@(test)
local_adopted_open_unwinds_every_allocation :: proc(t: ^testing.T) {
	f := make_fixture(t)
	defer cleanup_fixture(t, f)
	catalog := add_blue(t, f, true)
	i, found := lc.catalog_find(&catalog, "blue")
	need(t, found, "delegated member")
	image := fmt.tprintf("%s%s", header(f, "serve", "local", catalog.revision, 1),
	                    record(f, "blue", catalog.members[i].generation, fresh_expiry(t)))
	table: local.Table
	success: bool
	for fail_index in 1 ..= 32 {
		fd := pipe_text(t, image)
		state := Fail_At{parent = context.allocator, at = fail_index}
		options := local.Open_Options{mode = .Serve, audience = "local", profile_dir = f.profiles, fd = fd}
		code := local.open(&table, options, mem.Allocator{procedure = fail_at, data = &state})
		testing.expect(t, posix.fcntl(posix.FD(fd), .GETFD) < 0 && posix.errno() == .EBADF)
		testing.expect_value(t, local.close(&table), q.Code.Ok)
		if code == .Ok {
			testing.expect_value(t, state.seen, fail_index - 1)
			success = true
			break
		}
		need(t, code == .Out_Of_Memory, "propagate the injected allocation failure")
	}
	testing.expect(t, success && !file_exists(f.marker), "all startup allocation failures settled without acquisition")
}

@(test)
local_read_requires_eof_within_one_budget :: proc(t: ^testing.T) {
	f := make_fixture(t)
	defer cleanup_fixture(t, f)
	image := fmt.tprintf("%s%s", header(f, "cli", "local", 0, 1), record(f, "default", 0, fresh_expiry(t)))
	fds: [2]posix.FD
	need(t, posix.pipe(&fds) == .OK, "inherited pipe")
	defer posix.close(fds[1])
	need(t, posix.write(fds[1], raw_data(image), uint(len(image))) == len(image), "write frame while keeping writer open")
	table: local.Table
	options := local.Open_Options{mode = .CLI, audience = "local", profile_dir = f.profiles, fd = i32(fds[0])}
	testing.expect_value(t, local.open(&table, options), q.Code.Timeout)
	testing.expect(t, posix.fcntl(fds[0], .GETFD) < 0 && posix.errno() == .EBADF)
	testing.expect(t, !file_exists(f.marker), "a prefix before EOF cannot authorize work")
}
