#+test

#+build darwin
package deliverylocal

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:testing"
import "core:time"
import dd ".."

@(private = "file")
IMAGE_TEST_PID :: posix.pid_t(61341)

@(private = "file")
IMAGE_TEST_NOW :: u64(100_000_000)

@(private = "file")
IMAGE_TEST_DIRS :: [7]cstring{"home", "config", "data", "state", "cache", "scratch", "work dir"}

@(private = "file")
Image_Test_Fixture :: struct {
	path: string,
	parent, exe: posix.FD,
	dirs: [7]posix.FD,
	dir_paths: [7][PATH_CAP]u8,
	exe_path, parent_path: [PATH_CAP]u8,
	created: [7]bool,
	exe_created: bool,
	words: [3]string,
	operand: [12]u8,
	request: Image_Child_Request,
	buffers: ^[2][IMAGE_CHILD_STREAM_MAX]u8,
}

@(private = "file")
image_test_open :: proc(t: ^testing.T, f: ^Image_Test_Fixture) -> bool {
	f.parent, f.exe = -1, -1
	for &fd in f.dirs do fd = -1
	path, made := os.make_directory_temp("", "noko image custody-*", context.allocator)
	if !testing.expect_value(t, made, nil) do return false
	f.path = path
	parent, opened := os.open(path)
	if !testing.expect_value(t, opened, nil) do return false
	f.parent = posix.FD(posix.fcntl(posix.FD(os.fd(parent)), .DUPFD_CLOEXEC, i32(10)))
	closed := os.close(parent)
	if !testing.expect(t, f.parent >= 0 && closed == nil) do return false
	parent_len := fd_path(f.parent, &f.parent_path)
	if !testing.expect(t, parent_len > 0) do return false
	pins: [7]Image_Child_Directory
	for name, i in IMAGE_TEST_DIRS {
		if !testing.expect_value(t, posix.mkdirat(f.parent, name, file_mode(0o700)), posix.result.OK) do return false
		f.created[i] = true
		f.dirs[i] = posix.openat(f.parent, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {})
		if !testing.expect(t, f.dirs[i] >= 0) do return false
		stat: posix.stat_t
		size := fd_path(f.dirs[i], &f.dir_paths[i])
		if !testing.expect(t, size > 0 && posix.fstat(f.dirs[i], &stat) == .OK) do return false
		pins[i] = {f.dirs[i], string(f.dir_paths[i][:size]), identity(stat)}
	}
	f.exe = posix.openat(f.parent, "notarytool", {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC}, file_mode(0o700))
	if !testing.expect(t, f.exe >= 0) do return false
	f.exe_created = true
	// Plain inert bytes. The spawn double never passes this file to Darwin.
	bytes := transmute([]u8)string("inert child fixture")
	if !testing.expect_value(t, write_all(f.exe, bytes), dd.Error.None) ||
	   !testing.expect_value(t, close_end(&f.exe), dd.Error.None) {return false}
	f.exe = posix.openat(f.parent, "notarytool", {.NOFOLLOW, .CLOEXEC}, {})
	if !testing.expect(t, f.exe >= 0) do return false
	stat: posix.stat_t
	size := fd_path(f.exe, &f.exe_path)
	if !testing.expect(t, size > 0 && posix.fstat(f.exe, &stat) == .OK) do return false
	program := string(f.exe_path[:size])
	copy(f.operand[:], "spaced input")
	f.words = {program, "submit", string(f.operand[:])}
	f.request = {
		tool = .Notarytool, action = .Submit, executable = f.exe,
		pin = {program, identity(stat), dd.digest_bytes(bytes)},
		developer_root = string(f.parent_path[:parent_len]), words = f.words[:],
		cwd = pins[6], roots = {pins[0], pins[1], pins[2], pins[3], pins[4], pins[5]},
		start_after = IMAGE_TEST_NOW-2, engine_clock = IMAGE_TEST_NOW-1,
		deadline = IMAGE_TEST_NOW + 100_000_000, request_deadline = IMAGE_TEST_NOW + 3_500_000,
	}
	allocated: mem.Allocator_Error
	f.buffers, allocated = new([2][IMAGE_CHILD_STREAM_MAX]u8)
	return testing.expect_value(t, allocated, nil)
}

@(private = "file")
image_test_destroy :: proc(t: ^testing.T, f: ^Image_Test_Fixture) {
	if f.buffers != nil do free(f.buffers)
	testing.expect_value(t, close_end(&f.exe), dd.Error.None)
	if f.exe_created do testing.expect_value(t, posix.unlinkat(f.parent, "notarytool", {}), posix.result.OK)
	for name, i in IMAGE_TEST_DIRS {
		testing.expect_value(t, close_end(&f.dirs[i]), dd.Error.None)
		if f.created[i] do testing.expect_value(t, posix.unlinkat(f.parent, name, {.REMOVEDIR}), posix.result.OK)
	}
	testing.expect_value(t, close_end(&f.parent), dd.Error.None)
	if f.path != "" {
		testing.expect_value(t, os.remove(f.path), nil)
		delete(f.path)
	}
}

@(private = "file")
Image_Test_Call :: enum {Setup, Current, Final, Spawn, Destroy, Writer, Out, Err, Close, Observe, Poll, Signal, Wait, Sleep}

@(private = "file")
Image_Test_Step :: struct {
	call: Image_Test_Call,
	pid, target: posix.pid_t,
	signal: posix.Signal,
	why: posix.Errno,
	value: i32,
	err: dd.Error,
	advance, stamp: u64,
	cancel, mutate: bool,
}

@(private = "file", thread_local)
image_script: struct {
	t: ^testing.T,
	fixture: ^Image_Test_Fixture,
	steps: []Image_Test_Step,
	index: int,
	writers, readers: [2]posix.FD,
	next_writer: int,
	now: u64,
	elapsed: time.Duration,
	cancelled: bool,
}

@(private = "file")
image_step :: proc(call: Image_Test_Call) -> Image_Test_Step {
	s := &image_script
	if !testing.expect(s.t, s.index < len(s.steps), fmt.tprintf("unexpected %v", call)) {
		return {why = .EINVAL, err = .IO, value = -1}
	}
	step := s.steps[s.index]
	s.index += 1
	testing.expect_value(s.t, call, step.call)
	s.now += step.advance
	s.elapsed += time.Duration(step.advance)
	if step.stamp != 0 do s.now = step.stamp
	s.cancelled |= step.cancel
	return step
}

@(private = "file")
image_setup :: proc(cwd, out, err: posix.FD) -> bool {
	step := image_step(.Setup)
	s := &image_script
	testing.expect_value(s.t, cwd, s.fixture.request.cwd.fd)
	testing.expect(s.t, out >= 10 && err >= 10 && out != err)
	testing.expect_value(s.t, posix.fcntl(out, .GETFD), posix.FD_CLOEXEC)
	testing.expect_value(s.t, posix.fcntl(err, .GETFD), posix.FD_CLOEXEC)
	s.writers = {out, err}
	// Mark each real pipe so the read double can independently identify
	// the writer it belongs to, even if production reverses its readers.
	testing.expect_value(s.t, write_all(out, {65}), dd.Error.None)
	testing.expect_value(s.t, write_all(err, {66}), dd.Error.None)
	return step.err == .None
}

@(private = "file")
image_spawn :: proc(pid: ^posix.pid_t, exe: cstring, argv, env: [^]cstring) -> i32 {
	step := image_step(.Spawn)
	s := &image_script
	f := s.fixture
	testing.expect_value(s.t, string(exe), f.request.pin.path)
	testing.expect_value(s.t, argv[0], exe)
	testing.expect_value(s.t, string(argv[1]), "submit")
	testing.expect_value(s.t, string(argv[2]), "spaced input")
	testing.expect_value(s.t, argv[3], nil)
	// Independent expected environment, including exact termination and
	// shared scratch paths. Nothing comes from the parent environment.
	for name, i in ([?]string{"HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME",
		"XDG_CACHE_HOME", "TMPDIR", "TMP", "TEMP", "LC_ALL", "PATH"}) {
		want: string
		if i < 8 {
			path: [PATH_CAP]u8
			n := fd_path(f.dirs[min(i, 5)], &path)
			want = fmt.tprintf("%s=%s", name, string(path[:n]))
		}
		if i == 8 do want = "LC_ALL=C"
		if i == 9 do want = "PATH="
		testing.expect_value(s.t, string(env[i]), want)
	}
	testing.expect_value(s.t, env[10], nil)
	pid^ = step.pid
	return step.value
}

@(private = "file")
image_destroy_actions :: proc() -> dd.Error {return image_step(.Destroy).err}

@(private = "file")
image_writer :: proc(fd: ^posix.FD) -> dd.Error {
	step := image_step(.Writer)
	s := &image_script
	if testing.expect(s.t, s.next_writer < len(s.writers)) {
		testing.expect_value(s.t, fd^, s.writers[s.next_writer])
		s.next_writer += 1
	}
	closed := close_end(fd)
	testing.expect_value(s.t, closed, dd.Error.None)
	return step.err
}

@(private = "file")
image_read :: proc(fd: posix.FD, bytes: []u8) -> (int, posix.Errno) {
	s := &image_script
	// The next script step selects the expected stream. Enforce a stable,
	// distinct real reader for each from its first use.
	if !testing.expect(s.t, s.index < len(s.steps)) do return -1, .EINVAL
	call := s.steps[s.index].call
	if !testing.expect(s.t, call == .Out || call == .Err) do return -1, .EINVAL
	step := image_step(call)
	i := 0 if call == .Out else 1
	if s.readers[i] < 0 {
		s.readers[i] = fd
		marker: u8
		testing.expect_value(s.t, posix.read(fd, &marker, 1), 1)
		testing.expect_value(s.t, marker, u8(65+i))
	}
	testing.expect_value(s.t, fd, s.readers[i])
	testing.expect(s.t, fd != s.writers[0] && fd != s.writers[1] && fd != s.readers[1-i])
	n := int(step.value)
	if n > len(bytes) {
		testing.expect(s.t, false, "scripted read exceeds offered buffer")
		return -1, .EINVAL
	}
	if n > 0 {
		for &b in bytes[:n] do b = u8(65+i)
	}
	return n, step.why
}

@(private = "file")
image_reader_close :: proc(fd: ^posix.FD) -> dd.Error {
	if fd^ < 0 do return .None
	step := image_step(.Close)
	testing.expect_value(image_script.t, fd^, image_script.readers[step.value])
	closed := close_end(fd)
	testing.expect_value(image_script.t, closed, dd.Error.None)
	return step.err
}

@(private = "file")
image_observe :: proc(pid: posix.pid_t) -> (posix.pid_t, posix.Errno) {
	step := image_step(.Observe)
	testing.expect_value(image_script.t, pid, posix.pid_t(step.value))
	return step.pid, step.why
}

@(private = "file")
image_signal :: proc(pid: posix.pid_t, signal: posix.Signal) -> posix.Errno {
	step := image_step(.Signal)
	testing.expect_value(image_script.t, pid, step.pid)
	testing.expect_value(image_script.t, signal, step.signal)
	return step.why
}

@(private = "file")
image_wait :: proc(pid: posix.pid_t) -> (posix.pid_t, i32, posix.Errno) {
	step := image_step(.Wait)
	testing.expect_value(image_script.t, pid, IMAGE_TEST_PID if step.target == 0 else step.target)
	return step.pid, step.value, step.why
}

@(private = "file")
image_poll :: proc(delay: i32) -> dd.Error {
	step := image_step(.Poll)
	testing.expect_value(image_script.t, delay, step.value)
	return step.err
}

@(private = "file")
image_tick :: proc() -> time.Tick {return time.tick_add({}, image_script.elapsed)}

@(private = "file")
image_sleep :: proc(delay: time.Duration) {
	step := image_step(.Sleep)
	testing.expect_value(image_script.t, delay, time.Duration(step.advance))
}

@(private = "file")
image_clock :: proc() -> u64 {return image_script.now}

@(private = "file")
image_cancelled :: proc(data: rawptr) -> bool {
	testing.expect_value(image_script.t, data, rawptr(image_script.fixture))
	return image_script.cancelled
}

@(private = "file")
image_current :: proc(data: rawptr, now: u64) -> dd.Error {
	testing.expect_value(image_script.t, data, rawptr(image_script.fixture))
	testing.expect_value(image_script.t, now, image_script.now)
	return image_step(.Current).err
}

@(private = "file")
image_final_check :: proc(data: rawptr, r: Image_Child_Request) -> dd.Error {
	step := image_step(.Final)
	f := image_script.fixture
	testing.expect_value(image_script.t, data, rawptr(f))
	testing.expect_value(image_script.t, r.pin, f.request.pin)
	testing.expect_value(image_script.t, r.executable, f.exe)
	testing.expect_value(image_script.t, r.tool, Image_Child_Tool.Notarytool)
	testing.expect_value(image_script.t, r.action, Image_Child_Action.Submit)
	testing.expect_value(image_script.t, len(r.words), 3)
	testing.expect_value(image_script.t, r.words[2], "spaced input")
	if step.mutate do f.operand[0] = 'X'
	return step.err
}

@(private = "file")
image_test_run :: proc(t: ^testing.T, f: ^Image_Test_Fixture, request: Image_Child_Request,
                        steps: []Image_Test_Step, cancel := false) -> Image_Child_Result {
	// lifetime: all doubles borrow fixture and steps only during the call.
	image_script = {t = t, fixture = f, steps = steps, now = IMAGE_TEST_NOW,
		readers = {-1, -1}, writers = {-1, -1}, cancelled = cancel}
	child_test_hooks = {
		image_setup = image_setup, image_spawn = image_spawn, image_destroy = image_destroy_actions,
		image_close_writer = image_writer, image_read = image_read, image_poll = image_poll,
		image_clock = image_clock, observe = image_observe, signal = image_signal, reap = image_wait,
		tick = image_tick, sleep = image_sleep, close_reader = image_reader_close,
	}
	defer {
		child_test_hooks = {}
		image_script = {}
	}
	checks := Image_Child_Checks{f, image_cancelled, image_current, image_final_check}
	result := run_image_child(request, checks, &f.buffers[0], &f.buffers[1])
	testing.expect_value(t, image_script.index, len(steps))
	for fd in image_script.writers {
		if fd >= 0 do testing.expect(t, posix.fcntl(fd, .GETFD) < 0)
	}
	for fd in image_script.readers {
		if fd >= 0 do testing.expect(t, posix.fcntl(fd, .GETFD) < 0)
	}
	return result
}

@(private = "file")
IMAGE_START :: [7]Image_Test_Step{
	{call = .Setup}, {call = .Current}, {call = .Final},
	{call = .Spawn, pid = IMAGE_TEST_PID}, {call = .Destroy}, {call = .Writer}, {call = .Writer},
}

@(private = "file")
IMAGE_EOF :: [5]Image_Test_Step{
	{call = .Out}, {call = .Close}, {call = .Err}, {call = .Close, value = 1},
	{call = .Observe, pid = IMAGE_TEST_PID, value = i32(IMAGE_TEST_PID)},
}

@(private = "file")
IMAGE_REAP :: [3]Image_Test_Step{
	{call = .Signal, pid = -IMAGE_TEST_PID, signal = .SIGKILL, why = .EPERM},
	{call = .Wait, pid = IMAGE_TEST_PID, value = 19 << 8},
	{call = .Signal, pid = -IMAGE_TEST_PID, why = .ESRCH},
}

@(private = "file")
image_run_after_start :: proc(t: ^testing.T, f: ^Image_Test_Fixture, suffix: []Image_Test_Step,
                              start: [7]Image_Test_Step = IMAGE_START) -> Image_Child_Result {
	steps: [512]Image_Test_Step
	prefix := start
	n := copy(steps[:], prefix[:])
	n += copy(steps[n:], suffix)
	return image_test_run(t, f, f.request, steps[:n])
}

@(test)
image_child_denies_unbound_inputs_before_launch :: proc(t: ^testing.T) {
	f: Image_Test_Fixture
	defer image_test_destroy(t, &f)
	if !image_test_open(t, &f) do return
	for rejected, i in ([?]dd.Error{.Identity, .Identity, .Identity, .Identity, .Identity, .Bounds, .Identity, .Stale, .Timeout, .Identity}) {
		r := f.request
		words := f.words
		switch i {
		case 0: r.tool = Image_Child_Tool(99)
		case 1: r.action = .Detach
		case 2: r.developer_root = r.developer_root[:len(r.developer_root)-1]
		case 3:
			words[0] = "/usr/bin/notarytool"
			r.words = words[:]
		case 4: r.pin.id.inode += 1
		case 5:
			words[2] = "bad\x00word"
			r.words = words[:]
		case 6: r.roots.state = r.roots.home
		case 7: r.engine_clock = IMAGE_TEST_NOW + 1
		case 8: r.request_deadline = IMAGE_TEST_NOW
		case 9: r.cwd.path = r.roots.home.path
		}
		result := image_test_run(t, &f, r, nil)
		testing.expect_value(t, result.primary, rejected)
		testing.expect_value(t, result.cleanup, dd.Error.None)
		testing.expect(t, result.no_spawn && !result.spawn_attempted)
	}
	result := image_test_run(t, &f, f.request, nil, true)
	testing.expect_value(t, result.primary, dd.Error.Cancelled)
}

@(test)
image_child_setup_and_final_check_fail_closed :: proc(t: ^testing.T) {
	f: Image_Test_Fixture
	defer image_test_destroy(t, &f)
	if !image_test_open(t, &f) do return
	setup := [?]Image_Test_Step{{call = .Setup, err = .IO}, {call = .Destroy}, {call = .Writer}, {call = .Writer}}
	result := image_test_run(t, &f, f.request, setup[:])
	testing.expect(t, result.no_spawn && !result.spawn_attempted)
	testing.expect_value(t, result.primary, dd.Error.IO)
	for final in ([?]Image_Test_Step{
		{call = .Final, err = .Authority}, {call = .Final, mutate = true},
		{call = .Final, cancel = true, advance = 4_000_000},
		{call = .Final, advance = 3_500_000},
	}) {
		steps := [?]Image_Test_Step{{call = .Setup}, {call = .Current}, final,
			{call = .Destroy}, {call = .Writer}, {call = .Writer}}
		result = image_test_run(t, &f, f.request, steps[:])
		want := final.err
		if final.mutate do want = .Identity
		if final.cancel do want = .Cancelled
		if final.advance != 0 && !final.cancel do want = .Timeout
		testing.expect_value(t, result.primary, want)
		testing.expect(t, result.no_spawn && !result.spawn_attempted && !result.exact_launch)
		f.operand[0] = 's'
	}
	for spawn in ([?]Image_Test_Step{{call = .Spawn, value = 2}, {call = .Spawn}}) {
		steps := IMAGE_START
		steps[3] = spawn
		result = image_test_run(t, &f, f.request, steps[:])
		testing.expect_value(t, result.primary, dd.Error.IO)
		testing.expect_value(t, result.spawn_attempted, true)
		testing.expect_value(t, result.no_spawn, spawn.value != 0)
		testing.expect_value(t, result.cleanup, dd.Error.None if spawn.value != 0 else .Recovery_Required)
	}
}

@(test)
image_child_final_sample_wait_and_group_reuse :: proc(t: ^testing.T) {
	f: Image_Test_Fixture
	defer image_test_destroy(t, &f)
	if !image_test_open(t, &f) do return
	for late in ([?]bool{false, true}) {
		suffix := [?]Image_Test_Step{
			IMAGE_EOF[0], IMAGE_EOF[1], IMAGE_EOF[2], IMAGE_EOF[3], IMAGE_EOF[4], {call = .Current},
			IMAGE_REAP[0], {call = .Wait, pid = -1, why = .EINTR}, IMAGE_REAP[1],
			{call = .Signal, pid = -IMAGE_TEST_PID},
			{call = .Sleep, advance = 20_000_000},
			{call = .Signal, pid = -IMAGE_TEST_PID, why = .EPERM},
			{call = .Sleep, advance = 20_000_000},
			{call = .Signal, pid = -IMAGE_TEST_PID, why = .EINTR},
			{call = .Sleep, advance = 20_000_000}, IMAGE_REAP[2],
		}
		// Reused group is only probed with signal zero. Give this test
		// enough request time for a retry, independently of probe budget.
		f.request.request_deadline = IMAGE_TEST_NOW + 80_000_000
		if late do suffix[len(suffix)-1].advance = 4_940_000_000
		with_final: [len(suffix)+1]Image_Test_Step
		copy(with_final[:], suffix[:])
		with_final[len(suffix)] = {call = .Current}
		result := image_run_after_start(t, &f, with_final[:len(suffix)+(0 if late else 1)])
		testing.expect(t, result.launched && result.exact_launch && result.exit_observed && result.exact_reap)
		testing.expect(t, result.stdout.eof && result.stderr.eof && !result.leader_signalled)
		testing.expect_value(t, result.status, i32(19 << 8))
		testing.expect_value(t, result.exit_code, i32(19))
		testing.expect_value(t, result.group_signal_error, posix.Errno.EPERM)
		testing.expect_value(t, result.group_absent, !late)
		testing.expect_value(t, result.primary, dd.Error.Timeout if late else .None)
		testing.expect_value(t, result.cleanup, dd.Error.Recovery_Required if late else .None)
	}
	for reaped in ([?]posix.pid_t{IMAGE_TEST_PID+1, -1}) {
		suffix := [?]Image_Test_Step{
			IMAGE_EOF[0], IMAGE_EOF[1], IMAGE_EOF[2], IMAGE_EOF[3], IMAGE_EOF[4], {call = .Current},
			IMAGE_REAP[0], {call = .Wait, pid = reaped},
		}
		result := image_run_after_start(t, &f, suffix[:])
		testing.expect(t, !result.exact_reap && !result.group_absent && result.exit_code == -1)
		testing.expect_value(t, result.cleanup, dd.Error.Recovery_Required)
	}
}

@(test)
image_child_latches_stop_before_further_poll_or_authority :: proc(t: ^testing.T) {
	f: Image_Test_Fixture
	defer image_test_destroy(t, &f)
	if !image_test_open(t, &f) do return
	for stop in ([?]Image_Test_Step{
		{call = .Observe, value = i32(IMAGE_TEST_PID), cancel = true, advance = 3_500_000},
		{call = .Observe, value = i32(IMAGE_TEST_PID), stamp = IMAGE_TEST_NOW-1},
		{call = .Observe, value = i32(IMAGE_TEST_PID), advance = 3_500_000},
		{call = .Current, err = .Authority}, {call = .Current, err = .Identity},
	}) {
		steps: [12]Image_Test_Step
		steps[0] = {call = .Out, value = -1, why = .EINTR}
		steps[1] = {call = .Err, value = -1, why = .EAGAIN}
		steps[2] = {call = .Observe, value = i32(IMAGE_TEST_PID), why = .EINTR}
		n := 3
		if stop.call == .Current {
			steps[n] = stop
			n += 1
		} else {
			steps[2] = stop
		}
		tail := [?]Image_Test_Step{
			{call = .Signal, pid = -IMAGE_TEST_PID, signal = .SIGKILL, why = .EPERM},
			{call = .Signal, pid = IMAGE_TEST_PID, signal = .SIGKILL},
			{call = .Wait, pid = IMAGE_TEST_PID, value = 9}, IMAGE_REAP[2],
			IMAGE_EOF[0], IMAGE_EOF[1], IMAGE_EOF[2], IMAGE_EOF[3],
		}
		n += copy(steps[n:], tail[:])
		result := image_run_after_start(t, &f, steps[:n])
		want := stop.err
		if stop.cancel do want = .Cancelled
		if stop.stamp != 0 do want = .Stale
		if stop.advance != 0 && !stop.cancel do want = .Timeout
		testing.expect_value(t, result.primary, want)
		testing.expect_value(t, result.cleanup, dd.Error.Recovery_Required)
		testing.expect(t, result.leader_signalled && result.exact_reap && result.group_absent && result.exit_code == -1)
	}
	// Both EOFs and exit are already known. The final iteration still
	// checks permission and retains that denial through terminal reap.
	suffix := [?]Image_Test_Step{
		IMAGE_EOF[0], IMAGE_EOF[1], IMAGE_EOF[2], IMAGE_EOF[3], IMAGE_EOF[4],
		{call = .Current, err = .Authority}, IMAGE_REAP[0], IMAGE_REAP[1], IMAGE_REAP[2],
	}
	result := image_run_after_start(t, &f, suffix[:])
	testing.expect_value(t, result.primary, dd.Error.Authority)
	testing.expect_value(t, result.cleanup, dd.Error.None)
	testing.expect(t, result.exact_reap && result.group_absent && !result.leader_signalled)

	// A longer grant still polls at most 20 ms. Permission lost after
	// custody finality vetoes completion without another signal or wait.
	f.request.request_deadline = IMAGE_TEST_NOW + 75_000_000
	post_custody := [?]Image_Test_Step{
		{call = .Out, value = -1, why = .EAGAIN}, {call = .Err, value = -1, why = .EINTR},
		{call = .Observe, value = i32(IMAGE_TEST_PID), why = .EINTR}, {call = .Current}, {call = .Poll, value = 20},
		IMAGE_EOF[0], IMAGE_EOF[1], IMAGE_EOF[2], IMAGE_EOF[3], IMAGE_EOF[4],
		{call = .Current}, IMAGE_REAP[0], IMAGE_REAP[1], IMAGE_REAP[2],
		{call = .Current, err = .Identity},
	}
	result = image_run_after_start(t, &f, post_custody[:])
	testing.expect_value(t, result.primary, dd.Error.Identity)
	testing.expect_value(t, result.cleanup, dd.Error.None)
	testing.expect(t, result.exact_reap && result.group_absent)
}

@(test)
image_child_preserves_first_io_and_never_signals_after_lost_custody :: proc(t: ^testing.T) {
	f: Image_Test_Fixture
	defer image_test_destroy(t, &f)
	if !image_test_open(t, &f) do return
	for loss in ([?]Image_Test_Step{
		{call = .Observe, value = i32(IMAGE_TEST_PID), pid = IMAGE_TEST_PID+1},
		{call = .Observe, value = i32(IMAGE_TEST_PID), why = .ECHILD},
	}) {
		suffix := [?]Image_Test_Step{
			{call = .Out, value = -1, why = .EAGAIN}, IMAGE_EOF[2], IMAGE_EOF[3], IMAGE_EOF[4],
			{call = .Current}, {call = .Poll, value = 3},
			{call = .Out, value = -1, why = .EBADF}, loss, IMAGE_REAP[1], IMAGE_EOF[0], IMAGE_EOF[1],
		}
		result := image_run_after_start(t, &f, suffix[:])
		testing.expect_value(t, result.primary, dd.Error.IO)
		testing.expect_value(t, result.cleanup, dd.Error.Recovery_Required)
		testing.expect(t, result.exit_observed && result.lost_custody && result.exact_reap &&
			!result.group_signalled && !result.leader_signalled && !result.group_absent)
	}
}

@(test)
image_child_supervises_positive_pid_after_setup_or_close_failure :: proc(t: ^testing.T) {
	f: Image_Test_Fixture
	defer image_test_destroy(t, &f)
	if !image_test_open(t, &f) do return
	for failed in ([?]int{4, 5, 6}) {
		start := IMAGE_START
		start[failed].err = .IO
		suffix := [?]Image_Test_Step{
			IMAGE_EOF[4], IMAGE_REAP[0], IMAGE_REAP[1], IMAGE_REAP[2],
			IMAGE_EOF[0], IMAGE_EOF[1], IMAGE_EOF[2], IMAGE_EOF[3],
		}
		result := image_run_after_start(t, &f, suffix[:], start)
		testing.expect_value(t, result.primary, dd.Error.IO)
		testing.expect_value(t, result.cleanup, dd.Error.IO)
		testing.expect(t, result.launched && result.exact_reap && result.group_absent)
	}
	suffix := [?]Image_Test_Step{
		IMAGE_EOF[0], {call = .Close, err = .Recovery_Required}, IMAGE_EOF[2], IMAGE_EOF[3], IMAGE_EOF[4],
		IMAGE_REAP[0], IMAGE_REAP[1], IMAGE_REAP[2],
	}
	result := image_run_after_start(t, &f, suffix[:])
	testing.expect_value(t, result.primary, dd.Error.Recovery_Required)
	testing.expect_value(t, result.cleanup, dd.Error.Recovery_Required)
	testing.expect(t, result.exact_reap && result.group_absent)
}

@(test)
image_child_independent_stream_cap_and_overflow_evidence :: proc(t: ^testing.T) {
	f: Image_Test_Fixture
	defer image_test_destroy(t, &f)
	if !image_test_open(t, &f) do return
	eof := IMAGE_EOF
	for overflow in ([?]int{-1, 0, 1, 2}) {
		suffix: [480]Image_Test_Step
		n := 0
		for _ in 0..<64 {
			iteration := [?]Image_Test_Step{
				{call = .Out, value = 4096}, {call = .Err, value = 4096},
				{call = .Observe, value = i32(IMAGE_TEST_PID)}, {call = .Current}, {call = .Poll, value = 3},
			}
			n += copy(suffix[n:], iteration[:])
		}
		loss := overflow == 2
		if overflow == -1 {
			tail := [?]Image_Test_Step{
				IMAGE_EOF[0], IMAGE_EOF[1], IMAGE_EOF[2], IMAGE_EOF[3], IMAGE_EOF[4], {call = .Current},
				IMAGE_REAP[0], IMAGE_REAP[1], IMAGE_REAP[2], {call = .Current},
			}
			n += copy(suffix[n:], tail[:])
		} else {
			if overflow != 1 {
				suffix[n] = {call = .Out, value = 1}
				n += 1
			} else {
				n += copy(suffix[n:], eof[:2])
			}
			if overflow == 1 {
				suffix[n] = {call = .Err, value = 1}
				n += 1
			} else {
				n += copy(suffix[n:], eof[2:4])
			}
			if loss {
				lost := [?]Image_Test_Step{{call = .Observe, value = i32(IMAGE_TEST_PID), why = .ECHILD}, IMAGE_REAP[1]}
				n += copy(suffix[n:], lost[:])
			} else {
				tail := [?]Image_Test_Step{IMAGE_EOF[4], IMAGE_REAP[0], IMAGE_REAP[1], IMAGE_REAP[2]}
				n += copy(suffix[n:], tail[:])
			}
			slice := eof[:2] if overflow != 1 else eof[2:4]
			n += copy(suffix[n:], slice)
		}
		result := image_run_after_start(t, &f, suffix[:n])
		testing.expect_value(t, result.primary, dd.Error.None if overflow == -1 else .Bounds)
		testing.expect_value(t, result.cleanup, dd.Error.Recovery_Required if loss else .None)
		testing.expect_value(t, result.lost_custody, loss)
		testing.expect_value(t, result.stdout.count, 262144)
		testing.expect_value(t, result.stderr.count, 262144)
		testing.expect_value(t, result.stdout.overflow, overflow == 0 || loss)
		testing.expect_value(t, result.stderr.overflow, overflow == 1)
		testing.expect_value(t, result.stdout.discarded, 1 if result.stdout.overflow else 0)
		testing.expect_value(t, result.stderr.discarded, 1 if result.stderr.overflow else 0)
		testing.expect(t, result.stdout.eof && result.stderr.eof)
		testing.expect_value(t, f.buffers[0][262143], u8('A'))
		testing.expect_value(t, f.buffers[1][262143], u8('B'))
	}
}

@(test)
image_child_limits_abort_discard_and_rejects_reserved_leader :: proc(t: ^testing.T) {
	f: Image_Test_Fixture
	defer image_test_destroy(t, &f)
	if !image_test_open(t, &f) do return
	start := IMAGE_START
	start[3].pid = 1
	reserved := [?]Image_Test_Step{
		{call = .Wait, target = 1, pid = -1, why = .ECHILD}, IMAGE_EOF[0], IMAGE_EOF[1], IMAGE_EOF[2], IMAGE_EOF[3],
	}
	result := image_run_after_start(t, &f, reserved[:], start)
	testing.expect_value(t, result.primary, dd.Error.Recovery_Required)
	testing.expect_value(t, result.cleanup, dd.Error.Recovery_Required)
	testing.expect(t, result.lost_custody && !result.exact_reap && !result.group_signalled && !result.leader_signalled)

	// A writer surviving signal and reap cannot keep discard running or
	// manufacture EOF. Preserve the initial cancellation and require recovery.
	prefix := [?]Image_Test_Step{
		{call = .Out, value = -1, why = .EAGAIN}, IMAGE_EOF[2], IMAGE_EOF[3],
		{call = .Observe, value = i32(IMAGE_TEST_PID), cancel = true},
		{call = .Signal, pid = -IMAGE_TEST_PID, signal = .SIGKILL},
		{call = .Signal, pid = IMAGE_TEST_PID, signal = .SIGKILL},
		{call = .Wait, pid = IMAGE_TEST_PID, value = 9}, IMAGE_REAP[2],
	}
	suffix: [len(prefix)+64+1]Image_Test_Step
	copy(suffix[:], prefix[:])
	for &step in suffix[len(prefix):len(suffix)-1] do step = {call = .Out, value = 4096}
	suffix[len(suffix)-1] = {call = .Close}
	result = image_run_after_start(t, &f, suffix[:])
	testing.expect_value(t, result.primary, dd.Error.Cancelled)
	testing.expect_value(t, result.cleanup, dd.Error.Recovery_Required)
	testing.expect_value(t, result.stdout.discarded, 262144)
	testing.expect(t, !result.stdout.eof && result.stderr.eof && result.exact_reap && result.group_absent)
}
