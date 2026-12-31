#+build darwin
package deliverylocal

import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"
import dd ".."

IMAGE_CHILD_STREAM_MAX :: 256 * 1024
IMAGE_CHILD_WORD_MAX :: 15

Image_Child_Tool :: enum {Invalid, Codesign, Ditto, Notarytool, Stapler, Spctl, Hdiutil}
Image_Child_Action :: enum {
	Invalid, Sign, Verify_Signature, Zip, Submit, Staple, Validate_Ticket, Assess,
	Create_Image, Verify_Image, Attach, Detach,
}

Image_Child_Pin :: struct {
	path: string,
	id: dd.Root_ID,
	digest: dd.Digest,
}

Image_Child_Directory :: struct {
	fd: posix.FD,
	path: string,
	id: dd.Root_ID,
}

Image_Child_Roots :: struct {
	home, config, data, state, cache, scratch: Image_Child_Directory,
}

// The native owner supplies the absolute invocation deadline computed at
// preparation and the enclosing request deadline, all in MONOTONIC_RAW ns.
Image_Child_Request :: struct {
	tool: Image_Child_Tool,
	action: Image_Child_Action,
	executable: posix.FD,
	pin: Image_Child_Pin,
	developer_root: string,
	words: []string,
	cwd: Image_Child_Directory,
	roots: Image_Child_Roots,
	start_after, engine_clock, deadline, request_deadline: u64,
}

// lifetime: the native owner holds the descriptors, strings and callback
// data exclusively through this synchronous operation and its own postflight.
// current checks live permission then operand custody. final_check compares
// the vector and held pin to the owner's independent sealed launch, remeasures
// the tool and proves host naming, operand and helper containment. Both must
// fail closed and be bounded. Neither callback may start, signal or wait.
Image_Child_Checks :: struct {
	data: rawptr,
	cancelled: proc(rawptr) -> bool,
	current: proc(rawptr, u64) -> dd.Error,
	final_check: proc(rawptr, Image_Child_Request) -> dd.Error,
}

Image_Child_Stream :: struct {
	count, discarded: int,
	eof, overflow: bool,
}

// A spawn attempt can be ambiguous. Inspect no_spawn and launched separately.
// status is attributable to the child only with exact_reap.
Image_Child_Result :: struct {
	primary, cleanup: dd.Error,
	spawn_attempted, no_spawn, launched: bool,
	exact_launch: bool,
	started, finished: u64,
	stdout, stderr: Image_Child_Stream,
	exit_observed, lost_custody, exact_reap, group_absent: bool,
	group_signalled, leader_signalled: bool,
	group_signal_error, leader_signal_error, group_probe_error, wait_error: posix.Errno,
	status, exit_code: i32,
}

@(private = "file")
Image_Child_Run :: struct {
	request: Image_Child_Request,
	checks: Image_Child_Checks,
	deadline, last, started: u64,
	checked_launch: bool,
	argv: [IMAGE_CHILD_WORD_MAX+1]cstring,
	slots: [IMAGE_CHILD_WORD_MAX][PATH_CAP]u8,
	vars: [11]cstring,
	env_slots: [10][PATH_CAP+32]u8,
}

@(private = "file")
image_child_path :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) >= PATH_CAP || path[0] != '/' || !utf8.valid_string(path) do return false
	for ch in transmute([]u8)path {
		if ch < ' ' || ch == 127 do return false
	}
	rest := path[1:]
	if rest[len(rest)-1] == '/' do return false
	for component in strings.split_iterator(&rest, "/") {
		if !valid_leaf(component) do return false
	}
	return true
}

@(private = "file")
image_child_action :: proc(tool: Image_Child_Tool, action: Image_Child_Action, verb: string) -> bool {
	switch action {
	case .Sign:             return tool == .Codesign && (verb == "--sign" || verb == "--force")
	case .Verify_Signature: return tool == .Codesign && verb == "--verify"
	case .Zip:              return tool == .Ditto && verb == "-c"
	case .Submit:           return tool == .Notarytool && verb == "submit"
	case .Staple:           return tool == .Stapler && verb == "staple"
	case .Validate_Ticket:  return tool == .Stapler && verb == "validate"
	case .Assess:           return tool == .Spctl && verb == "--assess"
	case .Create_Image:     return tool == .Hdiutil && verb == "create"
	case .Verify_Image:     return tool == .Hdiutil && verb == "verify"
	case .Attach:           return tool == .Hdiutil && verb == "attach"
	case .Detach:           return tool == .Hdiutil && verb == "detach"
	case .Invalid:          return false
	}
	return false
}

@(private = "file")
image_child_tool_path :: proc(tool: Image_Child_Tool, path, developer_root: string) -> bool {
	if !image_child_path(path) do return false
	switch tool {
	case .Codesign: return path == "/usr/bin/codesign"
	case .Ditto:    return path == "/usr/bin/ditto"
	case .Spctl:    return path == "/usr/sbin/spctl"
	case .Hdiutil:  return path == "/usr/bin/hdiutil"
	case .Notarytool, .Stapler:
		leaf := "notarytool" if tool == .Notarytool else "stapler"
		return image_child_path(developer_root) &&
			strings.has_prefix(path, developer_root) && len(path) > len(developer_root) &&
			path[len(developer_root)] == '/' && path[strings.last_index_byte(path, '/')+1:] == leaf
	case .Invalid: return false
	}
	return false
}

@(private = "file")
image_child_fd :: proc(fd: posix.FD, path: string, id: dd.Root_ID) -> (posix.stat_t, bool) {
	if fd < 0 || id.device == 0 || id.inode == 0 do return {}, false
	flags := posix.fcntl(fd, .GETFD)
	if flags < 0 || flags & posix.FD_CLOEXEC == 0 do return {}, false
	actual: [PATH_CAP]u8
	n := fd_path(fd, &actual)
	held, named: posix.stat_t
	// The owner checks every ancestor and proves immutable naming. This
	// final leaf observation binds the held file to the actual spawn path.
	if n == 0 || string(actual[:n]) != path ||
	   posix.fstat(fd, &held) != .OK || identity(held) != id ||
	   posix.lstat(cstring(raw_data(actual[:])), &named) != .OK || !stable(held, named) {
		return {}, false
	}
	return held, true
}

@(private = "file")
image_child_directory :: proc(dir: Image_Child_Directory) -> bool {
	if !image_child_path(dir.path) do return false
	stat, ok := image_child_fd(dir.fd, dir.path, dir.id)
	return ok && mode_of(stat) == DIR_MODE | 0o700 && stat.st_uid == posix.geteuid() &&
		no_acl(dir.fd)
}

@(private = "file")
image_child_bindings :: proc(r: ^Image_Child_Request) -> bool {
	exe, ok := image_child_fd(r.executable, r.pin.path, r.pin.id)
	if !ok do return false
	flags := posix.fcntl(r.executable, .GETFL)
	mode := mode_of(exe)
	if flags < 0 || transmute(posix.O_Flags)flags & posix.O_ACCMODE != {} ||
	   mode & 0o170000 != FILE_MODE || mode & 0o111 == 0 ||
	   mode & 0o6000 != 0 || exe.st_nlink != 1 || exe.st_size <= 0 ||
	   !image_child_directory(r.cwd) {return false}
	dirs := [?]Image_Child_Directory{r.roots.home, r.roots.config, r.roots.data,
		r.roots.state, r.roots.cache, r.roots.scratch}
	for dir, i in dirs {
		if !image_child_directory(dir) do return false
		for prior in dirs[:i] {
			if prior.id == dir.id || !disjoint(prior.path, dir.path) do return false
		}
	}
	return true
}

@(private = "file")
image_child_encode :: proc(run: ^Image_Child_Run) -> dd.Error {
	r := &run.request
	if len(r.words) < 2 || len(r.words) > IMAGE_CHILD_WORD_MAX do return .Bounds
	if r.words[0] != r.pin.path || r.pin.digest == (dd.Digest{}) ||
	   !image_child_tool_path(r.tool, r.pin.path, r.developer_root) ||
	   !image_child_action(r.tool, r.action, r.words[1]) {return .Identity}
	for word, i in r.words {
		if len(word) == 0 || len(word) >= PATH_CAP || strings.index_byte(word, 0) >= 0 do return .Bounds
		copy(run.slots[i][:], word)
		run.argv[i] = cstring(raw_data(run.slots[i][:]))
	}
	names := [?]string{"HOME=", "XDG_CONFIG_HOME=", "XDG_DATA_HOME=", "XDG_STATE_HOME=",
		"XDG_CACHE_HOME=", "TMPDIR=", "TMP=", "TEMP=", "LC_ALL=C", "PATH="}
	values := [len(names)]string{r.roots.home.path, r.roots.config.path, r.roots.data.path,
		r.roots.state.path, r.roots.cache.path, r.roots.scratch.path, r.roots.scratch.path,
		r.roots.scratch.path, "", ""}
	for name, i in names {
		value := values[i]
		if i < 8 && !image_child_path(value) do return .Identity
		copy(run.env_slots[i][:], name)
		copy(run.env_slots[i][len(name):], value)
		run.vars[i] = cstring(raw_data(run.env_slots[i][:]))
	}
	return .None
}

@(private = "file")
image_child_now :: proc() -> u64 {
	when ODIN_TEST {
		if child_test_hooks.image_clock != nil do return child_test_hooks.image_clock()
	}
	return install_clock(4) // CLOCK_MONOTONIC_RAW
}

@(private = "file")
image_child_time :: proc(run: ^Image_Child_Run, now: u64) -> dd.Error {
	if now == 0 || now < run.last do return .Stale
	run.last = now
	if now >= run.deadline do return .Timeout
	if now < max(run.request.start_after, run.request.engine_clock) do return .Stale
	return .None
}

@(private = "file")
image_child_sample :: proc(run: ^Image_Child_Run) -> dd.Error {
	if run.checks.cancelled(run.checks.data) do return .Cancelled
	return image_child_time(run, image_child_now())
}

@(private = "file")
image_child_stop :: proc(data: rawptr) -> (dd.Error, i32) {
	run := (^Image_Child_Run)(data)
	err := image_child_sample(run)
	if err == .None do err = run.checks.current(run.checks.data, run.last)
	if err == .None do err = image_child_sample(run)
	if err != .None do return err, 0
	return .None, i32(min(u64(20), (run.deadline-run.last) / 1_000_000))
}

@(private = "file")
image_child_final :: proc(data: rawptr, executable: cstring, argv: [^]cstring) -> dd.Error {
	run := (^Image_Child_Run)(data)
	err, _ := image_child_stop(run)
	if err != .None do return err
	if !image_child_bindings(&run.request) do return .Identity
	err = image_child_sample(run)
	if err != .None do return err
	err = run.checks.final_check(run.checks.data, run.request)
	if err != .None do return err
	if executable != run.argv[0] || argv != raw_data(run.argv[:]) do return .Identity
	for word, i in run.request.words {
		if len(word) == 0 || len(word) >= PATH_CAP ||
		   argv[i] != cstring(raw_data(run.slots[i][:])) ||
		   string(run.slots[i][:len(word)]) != word || run.slots[i][len(word)] != 0 {
			return .Identity
		}
	}
	if argv[len(run.request.words)] != nil do return .Identity
	err = image_child_sample(run)
	if err == .None {
		run.started = run.last
		run.checked_launch = true
	}
	return err
}

@(private = "file")
image_child_writer_close :: proc(fd: ^posix.FD) -> dd.Error {
	when ODIN_TEST {
		if child_test_hooks.image_close_writer != nil do return child_test_hooks.image_close_writer(fd)
	}
	return close_end(fd)
}

@(private = "file")
image_child_stream :: proc(facts: Child_Stream_Facts) -> Image_Child_Stream {
	return {facts.count, facts.discarded, facts.eof, facts.overflow}
}

@(private = "file")
image_child_buffers_overlap :: proc(stdout, stderr: ^[IMAGE_CHILD_STREAM_MAX]u8) -> bool {
	a, b := uintptr(stdout), uintptr(stderr)
	return max(a, b) - min(a, b) < IMAGE_CHILD_STREAM_MAX
}

// Only the native image owner may call this boundary. The fixed buffers are
// caller-owned, distinct and exclusively borrowed for this call. Counts
// delimit the evidence. EOF plus zero discard and no overflow is required
// before interpreting a stream. This does not attest to tool effects.
run_image_child :: proc(request: Image_Child_Request, checks: Image_Child_Checks,
                        stdout, stderr: ^[IMAGE_CHILD_STREAM_MAX]u8) -> Image_Child_Result {
	result := Image_Child_Result{primary = .Invalid, no_spawn = true, exit_code = -1}
	if stdout == nil || stderr == nil || image_child_buffers_overlap(stdout, stderr) ||
	   checks.cancelled == nil || checks.current == nil || checks.final_check == nil ||
	   request.start_after == 0 || request.engine_clock == 0 ||
	   request.deadline <= request.start_after || request.request_deadline <= request.start_after {
		return result
	}
	run := Image_Child_Run{request = request, checks = checks,
		deadline = min(request.deadline, request.request_deadline)}
	result.primary = image_child_sample(&run)
	if result.primary == .None do result.primary = image_child_encode(&run)
	if result.primary != .None do return result
	if !image_child_bindings(&run.request) {
		result.primary = .Identity
		return result
	}

	out, err := Pipe{-1, -1}, Pipe{-1, -1}
	result.primary = make_pipe(&out, true)
	if result.primary == .None do result.primary = make_pipe(&err, true)
	spawn := Child_Spawn_Facts{no_spawn = true}
	if result.primary == .None {
		spawn = spawn_child(run.argv[0], raw_data(run.argv[:]), raw_data(run.vars[:]),
			request.cwd.fd, out[1], err[1], nil, image_child_final, &run)
		result.primary = first_error(spawn.setup, spawn.cleanup)
	}
	result.spawn_attempted, result.no_spawn, result.launched = spawn.attempted, spawn.no_spawn, spawn.launched
	result.exact_launch = run.checked_launch && spawn.attempted
	result.started = run.started if spawn.attempted && !spawn.no_spawn else 0
	result.cleanup = spawn.cleanup
	result.cleanup = first_error(result.cleanup, image_child_writer_close(&out[1]))
	result.cleanup = first_error(result.cleanup, image_child_writer_close(&err[1]))
	if result.primary == .None && result.cleanup != .None do result.primary = .IO
	if spawn.pid <= 0 {
		if !spawn.no_spawn do result.cleanup = first_error(result.cleanup, .Recovery_Required)
		result.cleanup = first_error(result.cleanup, close_pipe(&out))
		result.cleanup = first_error(result.cleanup, close_pipe(&err))
		return result
	}

	readers := [2]posix.FD{out[0], err[0]}
	streams: [2]Child_Stream_Facts
	wait := Child_Wait_Facts{code = -1, lost_custody = !spawn.launched || spawn.pid <= 1}
	primary, cleanup := drain_child_core(nil, spawn.pid, 0, &readers, {stdout[:], stderr[:]},
		&streams, &wait, result.primary, image_child_stop, &run)
	result.primary = primary
	result.cleanup = first_error(result.cleanup, cleanup)
	result.stdout, result.stderr = image_child_stream(streams[0]), image_child_stream(streams[1])
	result.exit_observed, result.lost_custody = wait.exited, wait.lost_custody
	result.exact_reap, result.group_absent = wait.reaped, wait.group_absent
	result.group_signalled, result.leader_signalled = wait.group_signalled, wait.leader_signalled
	result.group_signal_error, result.leader_signal_error = wait.group_signal_error, wait.leader_signal_error
	result.group_probe_error, result.wait_error = wait.group_probe_error, wait.wait_error
	result.status, result.exit_code = wait.status, wait.code
	// Completion is still provisional after group finality. An invocation
	// already stopped by a primary or cleanup error only reads the clock.
	if result.primary == .None && result.cleanup == .None {
		result.primary, _ = image_child_stop(&run)
	}
	result.finished = image_child_now()
	finished_error := image_child_time(&run, result.finished)
	if result.cleanup == .None do result.primary = first_error(result.primary, finished_error)
	return result
}
