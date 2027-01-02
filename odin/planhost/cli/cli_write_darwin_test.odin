#+build darwin
#+test
package cli

import "core:c"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import fr "../../flowrun"

// `validate --help` over a full pipe, nonblocking and blocking, through the
// production write loop. Every wait here is bounded, so a write that never gives up is a failed
// test and not a hung one.

@(private = "file")
Peer :: struct {
	fd:      posix.FD, // the write end
	idle_ms: u64,
	err:     [256]u8,
	err_n:   int,
}

@(private = "file")
peer_write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	p := (^Peer)(ctx)
	if stream == .Err {
		p.err_n += copy(p.err[p.err_n:], data)
		return true
	}
	return fr.darwin_write_fd(i32(p.fd), data, p.idle_ms)
}

// Fills the pipe until it refuses a byte and returns how many it took.
@(private = "file")
fill :: proc(fd: posix.FD) -> (filled: int, ok: bool) {
	if posix.fcntl(fd, .SETFL, posix.O_Flags{.NONBLOCK}) < 0 {return}
	chunk: [4096]u8
	for size := len(chunk); size > 0; {
		n := posix.write(fd, raw_data(chunk[:]), uint(size))
		if n > 0 {
			filled += int(n)
			continue
		}
		if posix.errno() == .EINTR {continue}
		if posix.errno() != .EAGAIN {return}
		size /= 2
	}
	return filled, true
}

// Makes a filled pipe blocking again, as an inherited standard output is.
@(private = "file")
block :: proc(fd: posix.FD) -> bool {
	return posix.fcntl(fd, .SETFL, posix.O_Flags{}) >= 0 && status_flags(fd) & c.int(posix.O_NONBLOCK) == 0
}

@(private = "file")
status_flags :: proc(fd: posix.FD) -> c.int {
	return posix.fcntl(fd, .GETFL)
}

// Closes the read end when the writer is still busy after five seconds, which
// ends a write that waits for ever. It owns the read end.
@(private = "file")
Watchdog :: struct {
	fd:    posix.FD,
	done:  ^i32, // lifetime: the test's local, joined before it ends
	drain: bool, // read what arrives after a pause, as a resumed reader
	out:   ^[dynamic]u8, // lifetime: the test's, read after the join
	closed: ^posix.result, // lifetime: the idle test reads this after joining
}

@(private = "file")
watch :: proc(w: Watchdog) {
	defer {
		result := posix.close(w.fd)
		if w.closed != nil {w.closed^ = result}
	}
	start := time.tick_now()
	if w.drain {
		time.sleep(100 * time.Millisecond)
		chunk: [4096]u8
		for time.tick_since(start) < 5 * time.Second {
			fds := [1]posix.pollfd{{fd = w.fd, events = {.IN}}}
			if posix.poll(raw_data(fds[:]), 1, 100) <= 0 {continue}
			n := posix.read(w.fd, raw_data(chunk[:]), len(chunk))
			if n == 0 {return} // the writer closed its end
			if n > 0 {
				if _, err := append(w.out, ..chunk[:n]); err != nil {return}
			}
		}
		return
	}
	for sync.atomic_load(w.done) == 0 && time.tick_since(start) < 5 * time.Second {
		time.sleep(10 * time.Millisecond)
	}
}

@(private = "file")
Outcome :: struct {
	code:    int,
	elapsed: time.Duration,
	line:    bool, // the write_failed line went to standard error
}

@(private = "file")
help :: proc(peer: ^Peer) -> Outcome {
	host := Host{ctx = peer, write = peer_write}
	start := time.tick_now()
	code := execute_validate_windows(host, {"--help"}, context.allocator)
	return {code, time.tick_since(start), strings.contains(string(peer.err[:peer.err_n]), "write_failed")}
}

// An idle reader over a full pipe: `validate --help` gives up by its own bound,
// before the watchdog closes the read end, and leaves the flags it found, seen
// through a duplicate of the descriptor.
@(private = "file")
Idle_Stage :: enum {Pipe, Fill, Block, Dup, Flags, Thread, Done}

@(private = "file")
Idle_Audit :: struct {
	calls: [5]Idle_Stage,
	n: int,
	fds: [2]posix.FD,
	alias: posix.FD,
	closes: [3]int,
	joins, writes: int,
	closed: [3]posix.result,
	before, after: c.int,
	outcome: Outcome,
}

@(private = "file")
idle_call :: proc(a: ^Idle_Audit, step, refuse: Idle_Stage) -> bool {
	a.calls[a.n] = step
	a.n += 1
	return step != refuse
}

@(private = "file")
idle_close :: proc(a: ^Idle_Audit, fd: posix.FD, i: int) {
	a.closes[i] += 1
	a.closed[i] = posix.close(fd)
}

@(private = "file")
idle_setup :: proc(a: ^Idle_Audit, blocking: bool, refuse: Idle_Stage) -> Idle_Stage {
	if posix.pipe(&a.fds) != .OK {return .Pipe}
	read_held := true
	defer if read_held {idle_close(a, a.fds[0], 0)}
	defer idle_close(a, a.fds[1], 1)
	fill_allowed := idle_call(a, .Fill, refuse)
	_, filled := fill(a.fds[1])
	if !filled || !fill_allowed {return .Fill}
	if blocking && (!idle_call(a, .Block, refuse) || !block(a.fds[1])) {return .Block}
	if !idle_call(a, .Dup, refuse) {return .Dup}
	a.alias = posix.dup(a.fds[1])
	if a.alias < 0 {return .Dup}
	defer idle_close(a, a.alias, 2)
	a.before = status_flags(a.alias)
	if a.before < 0 || (a.before & c.int(posix.O_NONBLOCK) == 0) != blocking {return .Flags}
	done: i32
	if !idle_call(a, .Thread, refuse) {return .Thread}
	// lifetime: done and the audit result survive until thread.destroy joins.
	reader := thread.create_and_start_with_poly_data(Watchdog{fd = a.fds[0], done = &done, closed = &a.closed[0]}, watch)
	if reader == nil {return .Thread}
	read_held = false
	peer := Peer{fd = a.fds[1], idle_ms = 200}
	a.writes += 1
	a.outcome = help(&peer)
	a.after = status_flags(a.alias)
	sync.atomic_store(&done, 1)
	thread.destroy(reader)
	a.joins += 1
	a.closes[0] += 1
	return .Done
}

@(private = "file")
idle_reader :: proc(t: ^testing.T, blocking: bool) {
	ignore_sigpipe()
	for refuse in ([5]Idle_Stage{.Fill, .Block, .Dup, .Thread, .Done}) {
		if refuse == .Block && !blocking {continue}
		a := Idle_Audit{alias = -1}
		stage := idle_setup(&a, blocking, refuse)
		if !testing.expect_value(t, stage, refuse) {continue}
		prefix := [4]Idle_Stage{.Fill, .Block, .Dup, .Thread}
		n := 4
		if !blocking {
			prefix[1], prefix[2], n = .Dup, .Thread, 3
		}
		if refuse != .Done {
			for step, i in prefix[:n] {
				if step == refuse {n = i + 1; break}
			}
		}
		testing.expect_value(t, a.n, n)
		for step, i in prefix[:n] {testing.expect_value(t, a.calls[i], step)}
		for fd, i in a.fds {
			testing.expect_value(t, a.closes[i], 1)
			testing.expect_value(t, a.closed[i], posix.result.OK)
			testing.expect(t, status_flags(fd) < 0 && posix.errno() == .EBADF)
		}
		has_alias := refuse == .Thread || refuse == .Done
		testing.expect_value(t, a.closes[2], int(has_alias))
		if has_alias {
			testing.expect_value(t, a.closed[2], posix.result.OK)
			testing.expect(t, status_flags(a.alias) < 0 && posix.errno() == .EBADF)
		} else {
			testing.expect_value(t, a.alias, posix.FD(-1))
		}
		testing.expect_value(t, a.joins, int(refuse == .Done))
		testing.expect_value(t, a.writes, int(refuse == .Done))
		if refuse == .Done {
			testing.expect_value(t, a.outcome.code, 1)
			testing.expect(t, a.outcome.line)
			testing.expectf(t, a.outcome.elapsed < 4 * time.Second, "gave up only after %v", a.outcome.elapsed)
			testing.expect(t, a.before >= 0 && a.after >= 0)
			testing.expect_value(t, a.after, a.before)
		}
	}
}

@(test)
help_over_a_full_pipe_with_an_idle_reader_fails :: proc(t: ^testing.T) {
	idle_reader(t, false)
}

// The first write of a blocking descriptor must not wait in the kernel.
@(test)
help_over_a_full_blocking_pipe_with_an_idle_reader_fails :: proc(t: ^testing.T) {
	idle_reader(t, true)
}

// A closed reader over a full pipe fails at once, and the flags it found are
// put back, seen through a duplicate of the descriptor.
@(private = "file")
closed_reader :: proc(t: ^testing.T, blocking: bool) {
	ignore_sigpipe()
	fds: [2]posix.FD
	if !testing.expect_value(t, posix.pipe(&fds), posix.result.OK) {return}
	defer posix.close(fds[1])
	_, ok := fill(fds[1]) // leaves the writer nonblocking
	if ok && blocking {ok = block(fds[1])}
	posix.close(fds[0])
	if !testing.expect(t, ok) {return}
	alias := posix.dup(fds[1])
	if !testing.expect(t, alias >= 0) {return}
	defer posix.close(alias)
	before := status_flags(alias)
	if !testing.expect(t, before >= 0) {return}
	testing.expect_value(t, before & c.int(posix.O_NONBLOCK) == 0, blocking)
	peer := Peer{fd = fds[1], idle_ms = 2000}
	got := help(&peer)
	after := status_flags(alias)
	testing.expect(t, after >= 0)
	testing.expect_value(t, after, before) // restored after EPIPE
	testing.expect_value(t, got.code, 1)
	testing.expect(t, got.line)
	testing.expectf(t, got.elapsed < time.Second, "a closed reader was waited for: %v", got.elapsed)
}

@(test)
help_over_a_closed_pipe_fails :: proc(t: ^testing.T) {
	closed_reader(t, false)
}

@(test)
help_over_a_closed_blocking_pipe_fails :: proc(t: ^testing.T) {
	closed_reader(t, true)
}

@(private = "file")
resumed_reader :: proc(t: ^testing.T, blocking: bool) {
	ignore_sigpipe()
	fds: [2]posix.FD
	if !testing.expect_value(t, posix.pipe(&fds), posix.result.OK) {return}
	filled, ok := fill(fds[1])
	if ok && blocking {ok = block(fds[1])}
	alias := posix.dup(fds[1])
	out, err := make([dynamic]u8, 0, filled + len(VALIDATE_HELP_TEXT))
	defer delete(out)
	if !testing.expect(t, ok && alias >= 0 && err == nil) {
		if alias >= 0 {posix.close(alias)}
		posix.close(fds[0])
		posix.close(fds[1])
		return
	}
	done: i32
	// lifetime: done and out are locals above; thread.destroy joins before they are read or released.
	reader := thread.create_and_start_with_poly_data(Watchdog{fd = fds[0], done = &done, drain = true, out = &out}, watch)
	if !testing.expect(t, reader != nil) {
		posix.close(fds[0])
		posix.close(fds[1])
		posix.close(alias)
		return
	}
	before := status_flags(alias)
	peer := Peer{fd = fds[1], idle_ms = 3000}
	got := help(&peer)
	testing.expect_value(t, status_flags(alias), before)
	posix.close(alias)
	posix.close(fds[1]) // the reader ends at the end of the stream
	thread.destroy(reader)
	testing.expect_value(t, got.code, 0)
	testing.expect_value(t, peer.err_n, 0)
	if testing.expect_value(t, len(out), filled + len(VALIDATE_HELP_TEXT)) {
		testing.expect_value(t, string(out[filled:]), VALIDATE_HELP_TEXT)
	}
}

@(test)
help_over_a_resumed_pipe_is_written_once :: proc(t: ^testing.T) {
	resumed_reader(t, false)
}

@(test)
help_over_a_resumed_blocking_pipe_is_written_once :: proc(t: ^testing.T) {
	resumed_reader(t, true)
}
