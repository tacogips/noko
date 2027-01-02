#+build darwin
package approval

import "core:mem"
import "core:strings"
import "core:sys/posix"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

@(private)
command_source :: proc(w: ^local.Workspace, p: dd.Bundle_Pin, allocator: mem.Allocator) -> (posix.FD, dd.Bundle, dd.Error) {
	box, manifest, o := local.open_staged(w, p, allocator)
	if o.primary != .None {return -1, {}, o.primary}
	if o.cleanup != .None {return -1, {}, o.cleanup}
	defer delete(manifest, allocator)
	b, id, inspected := local.inspect_at(box, dd.BUNDLE_NAME, manifest, p, allocator)
	app := posix.FD(-1)
	if inspected.primary == .None && inspected.cleanup == .None {
		app = posix.openat(box, dd.BUNDLE_NAME, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	}
	box_closed := posix.close(box)
	err := inspected.primary
	if err == .None {err = inspected.cleanup}
	if err == .None && (box_closed != .OK || app < 0 || file_id(app) != id) {err = .Identity}
	if err != .None {
		if app >= 0 && posix.close(app) != .OK {err = .IO}
		return -1, {}, err
	}
	return app, b, .None
}

@(private)
private_command_path :: proc(s: Site, run: posix.FD) -> bool {
	tmp := posix.getenv("TMPDIR")
	if tmp == nil || string(tmp) == "" {return fail(s, "command.TMPDIR", "private scratch", "missing")}
	resolved: [4096]u8
	kernel_path: [1024]u8
	if posix.realpath(tmp, raw_data(resolved[:])) == nil ||
	   posix.fcntl(run, posix.FCNTL_Cmd(50), raw_data(kernel_path[:])) < 0 {
		return fail(s, "command.runPath", "resolved pinned path", posix.errno())
	}
	base := string(cstring(raw_data(resolved[:])))
	path := string(cstring(raw_data(kernel_path[:])))
	n := len(base)
	leaf := path[strings.last_index_byte(path, '/')+1:]
	if n <= 1 || len(path) <= n || path[:n] != base || path[n] != '/' ||
	   !strings.has_prefix(leaf, "run.") || len(leaf) == len("run.") {
		return fail(s, "command.runPath", "private launcher run under TMPDIR", path)
	}
	return true
}

// Seed the command witness under a borrowed, exclusively leased OfflineRun
// directory below TMPDIR. The coordinator supplies the launcher-owned fd and
// pins produced by its actual stage command. The cut persists for that same
// launcher to preview and recover, and the launcher owns removal of the run.
prepare_command_cut :: proc(run: posix.FD, previous, current, target: dd.Bundle_Pin) -> bool {
	s := Site{"foreground launcher recovery cut", 0}
	if run < 0 {return fail(s, "command.runDescriptor", "nonnegative leased descriptor", run)}
	pins := [3]dd.Bundle_Pin{previous, current, target}
	for pin, i in pins {
		if pin.generation == {} || pin.digest == {} {
			return fail(s, "command.pin", "nonempty generation and digest", pin)
		}
		for prior in pins[:i] {
			if pin.generation == prior.generation {
				return fail(s, "command.pin", "distinct generation", pin)
			}
		}
	}
	if !private_command_path(s, run) {return false}
	locked := held(s, run) or_return
	if !same(s, "command.runLease", true, locked) {return false}
	f := Fixture{parent_fd = -1, work_fd = -1, root_fd = -1, command_stages = true}
	f.work_fd = posix.openat(run, "workspace", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	f.root_fd = posix.openat(run, "install", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	ok := f.work_fd >= 0 && f.root_fd >= 0
	if !ok {
		fail(s, "command.directories", "open workspace and install", posix.errno())
	} else if bind_fixture(s, &f, run) {
		context.user_ptr = &f
		_, ok = seed_pinned(s, &f, .Recover, previous, current, target)
	} else {
		ok = false
	}
	return fixture_close(s, &f) && ok
}
