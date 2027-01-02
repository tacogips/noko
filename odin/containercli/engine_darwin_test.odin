#+test
#+build darwin
package containercli

// The one availability probe against private fake runners. The environment is
// process wide, so this package's tests run on one thread.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import "../specialisthost/testfds"

@(private = "file")
spell :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

// A fresh private directory below TMPDIR.
@(private = "file")
folder :: proc(t: ^testing.T) -> string {
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	template := transmute([]u8)strings.concatenate({base, "/probe.XXXXXXXX", "\x00"}, context.temp_allocator)
	if posix.mkdtemp(raw_data(template)) == nil {testing.fail_now(t, "cannot create a fixture directory")}
	return string(template[:len(template) - 1])
}

// An executable shell script at root/name.
@(private = "file")
runner :: proc(t: ^testing.T, root, name, body: string) -> string {
	path := fmt.tprintf("%s/%s", root, name)
	fd := posix.open(spell(path), {.WRONLY, .CREAT, .EXCL, .CLOEXEC}, transmute(posix.mode_t)u16(0o700))
	if fd < 0 {testing.fail_now(t, "cannot create a fake runner")}
	defer posix.close(fd)
	text := fmt.tprintf("#!/bin/sh\n%s", body)
	testing.expect(t, posix.write(fd, raw_data(text), len(text)) == len(text))
	return path
}

@(private = "file")
text_of :: proc(path: string) -> string {
	data, error := os.read_entire_file(path, context.temp_allocator)
	return error == nil ? strings.trim_space(string(data)) : ""
}

@(private = "file")
number_of :: proc(path: string) -> posix.pid_t {
	value: int
	for digit in text_of(path) {
		if digit < '0' || digit > '9' {return 0}
		value = value * 10 + int(digit - '0')
	}
	return posix.pid_t(value)
}

// Gone within a bounded wait: a killed orphan is reaped by the system.
@(private = "file")
gone :: proc(pid: posix.pid_t) -> bool {
	for _ in 0 ..< 1000 {
		if posix.kill(pid, .NONE) != .OK {return true}
		time.sleep(5 * time.Millisecond)
	}
	return false
}

@(private = "file")
High :: struct {
	t:              ^testing.T,
	reader, writer: posix.FD,
	looked, ended:  bool,
}

// At the first look the streams are closed and the child still sleeps. The
// parent drops its writer, so the reader ends only if the child holds none.
@(private = "file")
look_for_end :: proc(data: rawptr, pid: posix.pid_t) -> Leader {
	h := (^High)(data)
	state := os_look(nil, pid)
	if !h.looked {
		h.looked = true
		testing.expect_value(h.t, state, Leader.Running)
		posix.close(h.writer)
		h.writer = -1
		ready := [1]posix.pollfd{{fd = h.reader, events = {.IN}}}
		byte: [1]u8
		h.ended = posix.poll(raw_data(ready[:]), 1, 1000) == 1 && posix.read(h.reader, raw_data(byte[:]), 1) == 0
	}
	return state
}

@(test)
a_probe_child_inherits_no_high_descriptor :: proc(t: ^testing.T) {
	limit: posix.rlimit
	if !testing.expect(t, posix.getrlimit(.NOFILE, &limit) == .OK) {return}
	before := limit
	limit.rlim_cur = max(limit.rlim_cur, 2048)
	if !testing.expect(t, posix.setrlimit(.NOFILE, &limit) == .OK) {return}
	defer posix.setrlimit(.NOFILE, &before)

	pipe: [2]posix.FD
	if !testing.expect(t, posix.pipe(&pipe) == .OK) {return}
	defer posix.close(pipe[0])
	high := posix.FD(posix.fcntl(pipe[1], .DUPFD, c.int(1500)))
	posix.close(pipe[1])
	if !testing.expect(t, high >= 1500) {return}
	h := High{t = t, reader = pipe[0], writer = high}
	defer if h.writer >= 0 {posix.close(h.writer)}

	root := folder(t)
	path := runner(t, root, "lingers", "exec >/dev/null 2>&1\nexec /bin/sleep 2\n")
	ops := OS_PROBE
	ops.data, ops.look = &h, look_for_end
	testing.expect(t, probe({path}, ops))
	testing.expect(t, h.looked && h.ended, "the child held the parent's high writer")
}

// Closes every listed descriptor but the one it is given, in the forked child.
@(private = "file")
refuse_one :: proc "contextless" (data: rawptr, fd: posix.FD) -> bool {
	return fd != (^posix.FD)(data)^ && posix.close(fd) == .OK
}

// A listed writer that cannot be closed refuses the probe before the runner is
// started, also when another of the same short batch was closed.
@(test)
a_probe_child_that_cannot_close_a_descriptor_never_runs :: proc(t: ^testing.T) {
	root := folder(t)
	marker := fmt.tprintf("%s/ran", root)
	path := runner(t, root, "marks", fmt.tprintf(": > '%s'\n", marker))
	pipe: [2]posix.FD
	if !testing.expect(t, posix.pipe(&pipe) == .OK) {return}
	defer posix.close(pipe[0])
	defer posix.close(pipe[1])
	// The lower one is listed first and closes.
	closed := posix.FD(posix.fcntl(pipe[1], .DUPFD, c.int(100)))
	defer posix.close(closed)
	kept := posix.FD(posix.fcntl(pipe[1], .DUPFD, c.int(closed) + 1))
	defer posix.close(kept)
	if !testing.expect(t, closed >= 100 && kept > closed) {return}

	ops := OS_PROBE
	ops.close, ops.close_data = refuse_one, &kept
	testing.expect(t, !probe({path}, ops))
	testing.expect(t, !os.exists(marker), "the runner started with the writer open")
	// The control: the same runner runs when every close succeeds.
	testing.expect(t, probe({path}))
	testing.expect(t, os.exists(marker))
}

@(private = "file")
Refusal :: struct {
	backing:  mem.Allocator,
	at, seen: int,
	hits:     int,
}

@(private = "file")
refusing :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Refusal)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		at := r.seen
		r.seen += 1
		if at == r.at {
			r.hits += 1
			return nil, .Out_Of_Memory
		}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Every word lost in turn, the last argument included: nothing is started and
// no pipe stays.
@(test)
a_probe_with_a_lost_word_starts_nothing :: proc(t: ^testing.T) {
	NAMES := [?]cstring{"HOME", "XDG_RUNTIME_DIR", "NOKO_PROBE_EXTRA"}
	saved: [3]string
	present: [3]bool
	for name, i in NAMES {
		value := posix.getenv(name)
		if value != nil {saved[i], present[i] = strings.clone(string(value), context.temp_allocator), true}
	}
	defer for name, i in NAMES {
		if present[i] {posix.setenv(name, spell(saved[i]), true)} else {posix.unsetenv(name)}
	}
	root := folder(t)
	posix.setenv("HOME", spell(root), true)
	posix.setenv("XDG_RUNTIME_DIR", spell(root), true)
	posix.setenv("NOKO_PROBE_EXTRA", "kept-out", true)
	path := runner(t, root, "records", fmt.tprintf("printf '%%s\\n' \"$*\" >> '%s/words'\n/usr/bin/env > '%s/environment'\n", root, root))
	args := []string{path, "--host", "unix:///private.sock", "image", "inspect", "example/image:1"}
	words := fmt.tprintf("%s/words", root)

	refused := 0
	for at := 0; at < 100; at += 1 {
		before, listed := testfds.take(context.temp_allocator)
		if !testing.expect(t, listed) {return}
		r := Refusal{backing = context.temp_allocator, at = at}
		healthy := probe(args, memory = {refusing, &r})
		testing.expect(t, testfds.same(before), "a descriptor stayed")
		if r.hits == 0 {
			testing.expect(t, healthy)
			break
		}
		refused += 1
		testing.expectf(t, !healthy && !os.exists(words), "allocation %d was lost and the runner ran", at)
	}
	// The vector, six words and at least HOME, PATH and XDG_RUNTIME_DIR.
	testing.expect(t, refused >= 10, "the words were hardly refused")
	testing.expect_value(t, text_of(words), "--host unix:///private.sock image inspect example/image:1")
	environment := text_of(fmt.tprintf("%s/environment", root))
	testing.expect(t, strings.contains(environment, "HOME=") && strings.contains(environment, "XDG_RUNTIME_DIR=") && strings.contains(environment, "PATH="))
	testing.expect(t, !strings.contains(environment, "NOKO_PROBE_EXTRA"))
}

@(private = "file")
Lost :: struct {
	kills, reaps: int,
}

@(private = "file")
look_lost :: proc(_: rawptr, _: posix.pid_t) -> Leader {return .Lost}
@(private = "file")
count_kill :: proc(data: rawptr, _: posix.pid_t) {(^Lost)(data).kills += 1}
@(private = "file")
count_reap :: proc(data: rawptr, _: posix.pid_t) -> bool {
	(^Lost)(data).reaps += 1
	return false
}

@(private = "file")
Timed_Probe :: struct {
	path: string,
	leader: posix.pid_t,
}

@(private = "file")
kill_after_record :: proc(data: rawptr, pid: posix.pid_t) {
	probe := (^Timed_Probe)(data)
	probe.leader = pid
	waiting := time.tick_now()
	for number_of(probe.path) <= 1 && time.tick_since(waiting) < 30 * time.Second {
		time.sleep(2 * time.Millisecond)
	}
	OS_PROBE.kill(nil, pid)
}

@(test)
a_failed_probe_leaves_no_member_of_its_group :: proc(t: ^testing.T) {
	root := folder(t)
	leader := fmt.tprintf("%s/leader", root)
	helper := fmt.tprintf("%s/helper", root)
	// The helper closes both streams and outlives its failing leader.
	failing := runner(t, root, "failing", fmt.tprintf(
		"(exec >/dev/null 2>&1; exec /bin/sleep 30) &\necho $! > '%s'\necho $$ > '%s'\nexit 1\n", helper, leader))
	testing.expect(t, !probe({failing}))
	orphan, first := number_of(helper), number_of(leader)
	if !testing.expect(t, orphan > 1 && first > 1) {return}
	testing.expect(t, gone(orphan), "a member of the failed group survived")
	testing.expect(t, posix.kill(first, .NONE) != .OK, "the leader was not reaped")

	succeeding := runner(t, root, "succeeding", "exit 0\n")
	testing.expect(t, probe({succeeding}))
	signalled := runner(t, root, "signalled", "kill -TERM $$\n")
	testing.expect(t, !probe({signalled}))
	slow := fmt.tprintf("%s/slow", root)
	stuck := runner(t, root, "stuck", fmt.tprintf("echo $$ > '%s'\nexec >/dev/null 2>&1\nexec /bin/sleep 30\n", slow))
	watch := Timed_Probe{path = slow}
	ops := OS_PROBE
	// lifetime: probe borrows the stack watch through its synchronous kill callback.
	ops.data, ops.kill = &watch, kill_after_record
	testing.expect(t, !probe({stuck}, ops, deadline = 500 * time.Millisecond))
	pid := number_of(slow)
	testing.expect(t, pid > 1, "the timed out leader did not record its PID")
	testing.expect_value(t, pid, watch.leader)
	if pid > 1 && pid == watch.leader {
		if !testing.expect(t, posix.kill(pid, .NONE) == .FAIL && posix.errno() == .ESRCH, "the timed out leader stayed") {
			// The staged missing-reap control leaves exactly this child waitable.
			_ = OS_PROBE.reap(nil, pid)
		}
	}

	// A leader that someone else reaped names nothing: nothing is signalled.
	lost: Lost
	ended := runner(t, root, "ended", "exit 1\n")
	testing.expect(t, !probe({ended}, Probe_Ops{data = &lost, look = look_lost, kill = count_kill, reap = count_reap}))
	testing.expect_value(t, lost.kills, 0)
	testing.expect_value(t, lost.reaps, 0)
	status: c.int
	testing.expect(t, posix.waitpid(-1, &status, {}) > 0)
}
