#+test
#+build darwin
package tui

// Pipe, allocation and launcher boundaries of the control adapter. They use
// owned pipes and synthetic system children only: no terminal, profile or store.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import host "../runhost"
import tc "../tuicontrol"

@(private = "file")
ignore_sigpipe :: proc() {
	ignore := transmute(proc "c" (_: posix.Signal))(uintptr(posix.SIG_IGN))
	_ = posix.signal(.SIGPIPE, ignore)
}

@(private = "file")
await_first_read :: proc(k: ^Control, reply: ^Wire_Reply) {
	k.reply = reply
	k.start = time.tick_now()
	k.core = {link = .Recovering, pending = .Read, generation = 1, request = 1, attempts = 1, deadline = 60_000}
}

// A controller waiting for its first read, with a pipe in place of the worker.
@(private = "file")
waiting_control :: proc(k: ^Control, reply: ^Wire_Reply) -> (writer: posix.FD, ok: bool) {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK {return -1, false}
	await_first_read(k, reply)
	// No child: pid stays zero, so retiring only closes descriptors.
	k.worker = {to = -1, from = fds[0], live = true, generation = 1}
	return fds[1], true
}

@(test)
split_reply_is_assembled :: proc(t: ^testing.T) {
	k := new(Control)
	defer free(k)
	reply := new(Wire_Reply)
	defer free(reply)
	writer, ok := waiting_control(k, reply)
	testing.expect(t, ok)
	defer posix.close(writer)
	defer posix.close(k.worker.from)

	sent := new(Wire_Reply)
	defer free(sent)
	sent.length = u32(size_of(Wire_Reply))
	sent.status = .Ok
	sent.generation, sent.request = 1, 1
	sent.target = {run_id = 7}
	sent.head = {revision = 5}
	sent.view.identity.run_id = 7
	sent.view.revision = 5
	frame := mem.ptr_to_bytes(sent)

	testing.expect(t, write_exact(writer, frame[:3]))
	pump_worker(k)
	testing.expect_value(t, k.core.pending, tc.Pending.Read)
	testing.expect_value(t, k.worker.got, 3)
	testing.expect_value(t, k.view.revision, u64(0))
	// The rest fits the pipe buffer only in pieces.
	for at := 3; at < len(frame); at += 4096 {
		testing.expect(t, write_exact(writer, frame[at:min(at + 4096, len(frame))]))
		pump_worker(k)
	}
	testing.expect_value(t, k.core.link, tc.Link.Live)
	testing.expect_value(t, k.view.revision, u64(5))
}

// One whole frame through the pipe, in pieces the pipe buffer can hold.
@(private = "file")
deliver :: proc(t: ^testing.T, k: ^Control, writer: posix.FD, sent: ^Wire_Reply) {
	frame := mem.ptr_to_bytes(sent)
	for at := 0; at < len(frame); at += 4096 {
		testing.expect(t, write_exact(writer, frame[at:min(at + 4096, len(frame))]))
		pump_worker(k)
	}
}

@(test)
late_and_mismatched_replies_change_nothing :: proc(t: ^testing.T) {
	k := new(Control)
	defer free(k)
	reply := new(Wire_Reply)
	defer free(reply)
	writer, ok := waiting_control(k, reply)
	testing.expect(t, ok)
	defer posix.close(writer)
	defer posix.close(k.worker.from)

	sent := new(Wire_Reply)
	defer free(sent)
	sent.length = u32(size_of(Wire_Reply))
	sent.status = .Ok
	sent.target = {run_id = 7}
	sent.head = {revision = 5}
	sent.view.revision = 5
	before := k.core

	sent.generation, sent.request = 1, 0
	deliver(t, k, writer, sent)
	testing.expect_value(t, k.core, before)
	sent.generation, sent.request = 0, 1
	deliver(t, k, writer, sent)
	testing.expect_value(t, k.core, before)
	// The matching reply after its deadline is as inert as a foreign one.
	k.core.deadline = 0
	before = k.core
	sent.generation, sent.request = 1, 1
	deliver(t, k, writer, sent)
	testing.expect_value(t, k.core, before)
	testing.expect_value(t, k.view.revision, u64(0))
	testing.expect_value(t, k.worker.got, 0)
	testing.expect(t, k.worker.live)
}

@(test)
malformed_cancel_reply_is_unknown_and_latched :: proc(t: ^testing.T) {
	k := new(Control)
	defer free(k)
	reply := new(Wire_Reply)
	defer free(reply)
	writer, ok := waiting_control(k, reply)
	testing.expect(t, ok)
	defer posix.close(writer)
	k.core.link, k.core.phase, k.core.pending = .Live, .Sending, .Cancel
	k.core.proposal = {target = {run_id = 7}, head = {revision = 5}, generation = 1}

	// A whole frame that states the wrong length.
	sent := new(Wire_Reply)
	defer free(sent)
	sent.status = .Ok
	sent.generation, sent.request = 1, 1
	deliver(t, k, writer, sent)

	testing.expect_value(t, k.core.notice, tc.Notice.Unknown)
	testing.expect(t, k.core.latched)
	testing.expect_value(t, k.core.latch, k.core.proposal)
	testing.expect_value(t, k.core.pending, tc.Pending.None)
	testing.expect(t, !k.worker.live)
}

@(test)
closed_reply_pipe_is_a_lost_worker :: proc(t: ^testing.T) {
	k := new(Control)
	defer free(k)
	reply := new(Wire_Reply)
	defer free(reply)
	writer, ok := waiting_control(k, reply)
	testing.expect(t, ok)
	// A partial frame followed by end of file.
	partial := [2]u8{1, 2}
	testing.expect(t, write_exact(writer, partial[:]))
	posix.close(writer)
	pump_worker(k)
	testing.expect_value(t, k.core.pending, tc.Pending.None)
	testing.expect_value(t, k.core.notice, tc.Notice.Stale)
	// The lost worker was retired, so its descriptors are closed.
	testing.expect(t, !k.worker.live)
}

@(test)
broken_pipes_are_errors :: proc(t: ^testing.T) {
	ignore_sigpipe()
	fds: [2]posix.FD
	testing.expect(t, posix.pipe(&fds) == .OK)
	posix.close(fds[0])
	data := [8]u8{}
	testing.expect(t, !write_exact(fds[1], data[:]))
	posix.close(fds[1])

	testing.expect(t, posix.pipe(&fds) == .OK)
	testing.expect(t, write_exact(fds[1], data[:3]))
	posix.close(fds[1])
	testing.expect(t, !read_exact(fds[0], data[:]))
	posix.close(fds[0])
}

@(test)
allocation_failure_precedes_the_terminal :: proc(t: ^testing.T) {
	context.allocator = mem.nil_allocator()
	testing.expect(t, !run_control(Selection{dir = "/nonexistent", name = "none", id = "1", run_id = 1}))
}

// --- the launcher with synthetic workers -------------------------------------

@(private = "file")
SCAN_LIMIT :: 1024
@(private = "file")
SENTINELS := [3]c.int{100, 101, 300}

@(private = "file")
open_descriptors :: proc() -> (open: [SCAN_LIMIT]bool) {
	for fd in 0 ..< SCAN_LIMIT {
		meta: posix.stat_t
		open[fd] = posix.fstat(posix.FD(fd), &meta) == .OK
	}
	return
}

@(private = "file")
allow_high_descriptors :: proc(t: ^testing.T) {
	limit: posix.rlimit
	testing.expect(t, posix.getrlimit(.NOFILE, &limit) == .OK)
	if limit.rlim_cur < SCAN_LIMIT {
		limit.rlim_cur = SCAN_LIMIT
		testing.expect(t, posix.setrlimit(.NOFILE, &limit) == .OK)
	}
}

// A private shell stands in for the worker. It reports what it inherited on the
// reply descriptor and then echoes the command pipe.
@(private = "file")
REPORTER :: `n=0; out=; while [ $n -lt 400 ]; do [ -e /dev/fd/$n ] && out="$out $n"; n=$((n+1)); done
for s in 0 1 2; do [ -c /dev/fd/$s ] || out="$out stream"; done
printf '%s home=%s tmp=%s\n' "$out" "${HOME-unset}" "${TMPDIR-unset}" >&4
exec /bin/cat <&3 >&4`

@(private = "file")
launch_shell :: proc(script: cstring, w: ^Worker) -> bool {
	argv := [?]cstring{"/bin/sh", "-c", script, nil}
	return launch_worker(argv[0], raw_data(argv[:]), w)
}

@(private = "file")
reaped :: proc(pid: posix.pid_t) -> bool {
	status: i32
	return posix.waitpid(pid, &status, {.NOHANG}) == -1 && posix.errno() == .ECHILD
}

@(test)
worker_inherits_only_the_protocol :: proc(t: ^testing.T) {
	ignore_sigpipe()
	allow_high_descriptors(t)
	null := posix.open("/dev/null", {.RDWR})
	testing.expect(t, null >= 0)
	defer posix.close(null)
	held: [len(SENTINELS)]posix.FD
	for target, i in SENTINELS {
		held[i] = posix.FD(posix.fcntl(null, .DUPFD, target))
		testing.expect_value(t, c.int(held[i]), target)
	}
	defer for fd in held {posix.close(fd)}
	before := open_descriptors()

	w: Worker
	testing.expect(t, launch_shell(REPORTER, &w))
	line: [256]u8
	n := 0
	for n < len(line) && read_exact(w.from, line[n:n + 1]) && line[n] != '\n' {n += 1}
	testing.expect_value(t, string(line[:n]), " 0 1 2 3 4 home=unset tmp=unset")

	sent := Wire_Request{length = u32(size_of(Wire_Request)), generation = 3, request = 9}
	got: Wire_Request
	testing.expect(t, write_exact(w.to, mem.ptr_to_bytes(&sent)))
	testing.expect(t, read_exact(w.from, mem.ptr_to_bytes(&got)))
	testing.expect_value(t, got, sent)

	pid := w.pid
	testing.expect(t, retire_worker(&w, 5000))
	testing.expect(t, reaped(pid))
	testing.expect(t, retire_worker(&w, 0))
	testing.expect(t, open_descriptors() == before)
}

@(test)
refused_spawn_releases_everything :: proc(t: ^testing.T) {
	before := open_descriptors()
	argv := [?]cstring{"/nonexistent/noko-worker", nil}
	w: Worker
	testing.expect(t, !launch_worker(argv[0], raw_data(argv[:]), &w))
	testing.expect_value(t, w, Worker{})
	testing.expect(t, open_descriptors() == before)
}

// Each round admits one more descriptor number, so setup fails after every
// partial acquisition until all of it fits.
@(test)
partial_setup_failure_releases_everything :: proc(t: ^testing.T) {
	before := open_descriptors()
	saved: posix.rlimit
	testing.expect(t, posix.getrlimit(.NOFILE, &saved) == .OK)
	argv := [?]cstring{"/bin/sleep", "30", nil}
	w: Worker
	launched := false
	failures := 0
	for ceiling in 3 ..< 64 {
		low := saved
		low.rlim_cur = type_of(low.rlim_cur)(ceiling)
		testing.expect(t, posix.setrlimit(.NOFILE, &low) == .OK)
		launched = launch_worker(argv[0], raw_data(argv[:]), &w)
		testing.expect(t, posix.setrlimit(.NOFILE, &saved) == .OK)
		if launched {break}
		failures += 1
		testing.expect_value(t, w, Worker{})
		testing.expect(t, open_descriptors() == before)
	}
	testing.expect(t, launched)
	// Two pipes and two copies cannot fit fewer than four free numbers.
	testing.expect(t, failures >= 4)
	pid := w.pid
	testing.expect(t, retire_worker(&w, 0))
	testing.expect(t, reaped(pid))
	testing.expect(t, open_descriptors() == before)
}

// With both protocol targets free, the pipes land on them in the parent.
@(test)
pipe_ends_on_protocol_targets_are_remapped :: proc(t: ^testing.T) {
	ignore_sigpipe()
	allow_high_descriptors(t)
	targets := [2]posix.FD{WORKER_IN, WORKER_OUT}
	aside: [2]posix.FD
	for target, i in targets {
		aside[i] = posix.FD(posix.fcntl(target, .DUPFD_CLOEXEC, c.int(500)))
		if aside[i] >= 0 {posix.close(target)}
	}
	defer for target, i in targets {
		if aside[i] >= 0 {
			posix.dup2(aside[i], target)
			posix.close(aside[i])
		}
	}
	before := open_descriptors()

	w: Worker
	testing.expect(t, launch_shell(REPORTER, &w))
	// The parent's command writer holds the child's reply target.
	testing.expect_value(t, w.to, WORKER_OUT)
	line: [256]u8
	n := 0
	for n < len(line) && read_exact(w.from, line[n:n + 1]) && line[n] != '\n' {n += 1}
	testing.expect_value(t, string(line[:n]), " 0 1 2 3 4 home=unset tmp=unset")
	sent := Wire_Request{length = u32(size_of(Wire_Request)), generation = 2, request = 4}
	got: Wire_Request
	testing.expect(t, write_exact(w.to, mem.ptr_to_bytes(&sent)))
	testing.expect(t, read_exact(w.from, mem.ptr_to_bytes(&got)))
	testing.expect_value(t, got, sent)

	pid := w.pid
	testing.expect(t, retire_worker(&w, 5000))
	testing.expect(t, reaped(pid))
	testing.expect(t, open_descriptors() == before)
}

@(test)
broken_send_to_a_launched_worker_is_an_error :: proc(t: ^testing.T) {
	ignore_sigpipe()
	before := open_descriptors()
	w: Worker
	testing.expect(t, launch_shell("exec 3<&-; echo r >&4; exec /bin/sleep 30", &w))
	// The line states that the command pipe has no reader any more.
	line: [2]u8
	testing.expect(t, read_exact(w.from, line[:]))
	sent := Wire_Request{length = u32(size_of(Wire_Request))}
	testing.expect(t, !write_exact(w.to, mem.ptr_to_bytes(&sent)))
	pid := w.pid
	testing.expect(t, retire_worker(&w, 0))
	testing.expect(t, reaped(pid))
	testing.expect(t, open_descriptors() == before)
}

@(test)
short_reply_from_a_launched_worker_is_lost_and_reaped :: proc(t: ^testing.T) {
	before := open_descriptors()
	k := new(Control)
	defer free(k)
	reply := new(Wire_Reply)
	defer free(reply)
	await_first_read(k, reply)
	testing.expect(t, launch_shell("printf ab >&4", &k.worker))
	k.worker.generation = 1
	pid := k.worker.pid
	started := time.tick_now()
	for k.worker.live && time.tick_since(started) < 10 * time.Second {
		pump_worker(k)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, !k.worker.live)
	testing.expect_value(t, k.core.pending, tc.Pending.None)
	testing.expect_value(t, k.core.notice, tc.Notice.Stale)
	testing.expect_value(t, k.view.revision, u64(0))
	testing.expect(t, !k.cleanup_failed)
	testing.expect(t, reaped(pid))
	testing.expect(t, open_descriptors() == before)
}

@(test)
stalled_worker_is_killed_and_reaped :: proc(t: ^testing.T) {
	before := open_descriptors()
	w: Worker
	testing.expect(t, launch_shell("exec /bin/sleep 30", &w))
	pid := w.pid
	started := time.tick_now()
	testing.expect(t, retire_worker(&w, 20))
	testing.expect(t, time.tick_since(started) < 10 * time.Second)
	testing.expect(t, reaped(pid))
	testing.expect(t, open_descriptors() == before)
}

@(test)
lost_ownership_is_a_cleanup_error :: proc(t: ^testing.T) {
	w: Worker
	testing.expect(t, launch_shell("exit 0", &w))
	status: i32
	for posix.waitpid(w.pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	testing.expect(t, !retire_worker(&w, 0))
	testing.expect(t, !w.live)
}

@(test)
statistics_fit_their_buffers :: proc(t: ^testing.T) {
	v := new(host.View)
	defer free(v)
	v.used = max(type_of(v.used))
	v.active_count = max(type_of(v.active_count))
	v.receipt_count = max(int)
	v.has_terminal = true
	for cause in type_of(v.terminal.cause) {
		v.terminal.cause = cause
		name := fmt.tprintf("%v", cause)
		testing.expect(t, len(name) <= CAUSE_BYTES, name)
		buf: [STATS_BYTES]u8
		testing.expect_value(t, stats_text(buf[:], v),
		                     fmt.tprintf("%s   steps %d   active %d   receipts %d", name, v.used, v.active_count, v.receipt_count))
		control: [CONTROL_STATS_BYTES]u8
		testing.expect_value(t, control_stats_text(control[:], v, true), fmt.tprintf("%s   receipts %d", name, v.receipt_count))
	}
	v.has_terminal, v.has_pending = false, true
	control: [CONTROL_STATS_BYTES]u8
	testing.expect(t, strings.has_prefix(control_stats_text(control[:], v, true), WAITING_PHASE))
}

@(test)
selection_parser_is_exact :: proc(t: ^testing.T) {
	good := []string{"--profile-dir", "/p", "--profile", "n", "--run-id", "7"}
	sel, ok := parse_selection(good)
	testing.expect(t, ok)
	testing.expect_value(t, sel, Selection{dir = "/p", name = "n", id = "7", run_id = 7})
	bad := [][]string{
		good[:5],
		{"--profile", "n", "--profile-dir", "/p", "--run-id", "7"},
		{"--profile-dir", "/p", "--profile-dir", "/p", "--run-id", "7"},
		{"--profile-dir", "/p", "--profile", "n", "--run-id", "07"},
		{"--profile-dir", "/p", "--profile", "n", "--run-id", "7", "--plain"},
	}
	for args in bad {
		_, accepted := parse_selection(args)
		testing.expect(t, !accepted)
	}
}
