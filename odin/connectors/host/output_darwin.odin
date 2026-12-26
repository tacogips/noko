#+build darwin
package connector_host

// The bounded write of the process sink. A caller stream is borrowed: it is made
// nonblocking only for one write, every wait is bounded by a deadline, and SIGINT,
// SIGTERM and SIGPIPE cannot end the process while its flags are changed. Flags and
// dispositions are the caller's again on return.
//
// Both are process state, so overlapping calls are coordinated. The handlers are shared:
// the first holder installs them and the last one restores what was there before. The
// flags of a stream live in its open file description, which two descriptor numbers may
// name, so one write at a time changes and restores them.

import "core:c"
import "core:sync"
import "core:sys/posix"
import "core:time"

foreign import output_libc "system:c"

@(private)
Pollfd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}

@(default_calling_convention = "c")
foreign output_libc {
	@(private, link_name = "poll")
	output_poll :: proc(fds: ^Pollfd, nfds: c.uint, timeout: c.int) -> c.int ---
}

@(private) SIGTERM :: 15
@(private) POLLOUT :: c.short(0x4)
@(private) O_NONBLOCK :: c.int(0x0004)
// Time one whole object or diagnostic may take to leave.
@(private) OUTPUT_TIME :: 10 * time.Second
// The longest single wait, so a stop is seen soon after it.
@(private) OUTPUT_STEP_MS :: 100
// Attempts at an interrupted restoration of the flags.
@(private) RESTORE_TRIES :: 16

// What is being written. A result of a stopped run is not delivered. The diagnostic
// that says so still gets to a reader that is ready for it.
@(private)
Output_Kind :: enum u8 {
	Result,
	Diagnostic,
}

@(private)
Guarded_Signal :: enum u8 {
	Pipe,
	Int,
	Term,
}

@(private)
Guarded :: bit_set[Guarded_Signal; u8]

@(private)
GUARDED_ALL :: Guarded{.Pipe, .Int, .Term}

// Who holds which handler, and what was there before the first holder.
@(private)
Signal_Share :: struct {
	mu:      sync.Mutex, // guards every field below
	holders: [Guarded_Signal]int,
	saved:   [Guarded_Signal]Sigaction,
	owed:    [Guarded_Signal]bool, // saved is the original and has not been put back
	// nil except in tests, where ctx is its argument.
	set:     proc(ctx: rawptr, sig: c.int, act: ^Sigaction, old: ^Sigaction) -> bool,
	ctx:     rawptr, // lifetime: the test's, which outlives the share
}

@(private)
process_signals: Signal_Share

@(private = "file")
signal_set :: proc(s: ^Signal_Share, sig: Guarded_Signal, act, old: ^Sigaction) -> bool {
	numbers := [Guarded_Signal]c.int{.Pipe = SIGPIPE, .Int = SIGINT, .Term = SIGTERM}
	if s.set != nil {return s.set(s.ctx, numbers[sig], act, old)}
	return cli_sigaction(numbers[sig], act, old) == 0
}

// Takes a share of each wanted handler. On a failure nothing is held.
@(private)
signals_acquire :: proc(s: ^Signal_Share, want: Guarded) -> (held: Guarded, ok: bool) {
	sync.mutex_lock(&s.mu)
	ok = true
	for sig in Guarded_Signal {
		if sig not_in want {continue}
		if s.holders[sig] == 0 {
			act := Sigaction{handler = sig == .Pipe ? SIG_IGN : transmute(uintptr)on_sigint}
			old: Sigaction
			if !signal_set(s, sig, &act, &old) {
				ok = false
				break
			}
			// After a failed restoration what is found here is our own handler, not the
			// original, which is still the saved one.
			if !s.owed[sig] {s.saved[sig] = old}
			s.owed[sig] = true
		}
		s.holders[sig] += 1
		held += {sig}
	}
	sync.mutex_unlock(&s.mu)
	if !ok {
		_ = signals_release(s, held)
		held = {}
	}
	return
}

// Gives the shares back. The last holder of a handler restores the original; false when
// that fails.
@(private)
signals_release :: proc(s: ^Signal_Share, held: Guarded) -> bool {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	ok := true
	for sig in Guarded_Signal {
		if sig not_in held {continue}
		s.holders[sig] -= 1
		if s.holders[sig] != 0 {continue}
		if signal_set(s, sig, &s.saved[sig], nil) {
			s.owed[sig] = false
		} else {
			ok = false
		}
	}
	return ok
}

// One write at a time changes a stream's flags. `mu` is held only to read and set
// `held`, never across a write, a wait on a stream or a callback.
@(private)
Stream_Gate :: struct {
	mu:    sync.Mutex,
	freed: sync.Cond,
	held:  bool, // under mu
}

@(private)
process_streams: Stream_Gate

// Waits for the gate inside the write's own budget, so a writer that re-enters from its
// own callback fails instead of hanging. A stop ends the wait of a result.
@(private = "file")
stream_enter :: proc(g: ^Stream_Gate, start: time.Tick, budget: time.Duration, kind: Output_Kind, ops: Write_Ops) -> bool {
	told := false
	for {
		sync.mutex_lock(&g.mu)
		if !g.held {
			g.held = true
			sync.mutex_unlock(&g.mu)
			return true
		}
		sync.mutex_unlock(&g.mu)
		left := budget - time.tick_since(start)
		if left <= 0 {return false}
		if kind == .Result && output_stopped(ops) {return false}
		if !told && ops.blocked != nil {ops.blocked(ops.ctx)}
		told = true
		sync.mutex_lock(&g.mu)
		if g.held {_ = sync.cond_wait_with_timeout(&g.freed, &g.mu, min(left, OUTPUT_STEP_MS * time.Millisecond))}
		sync.mutex_unlock(&g.mu)
	}
}

@(private = "file")
stream_leave :: proc(g: ^Stream_Gate) {
	sync.mutex_lock(&g.mu)
	g.held = false
	sync.cond_signal(&g.freed)
	sync.mutex_unlock(&g.mu)
}

// The calls of one write, nil except in tests; ctx is theirs.
@(private)
Write_Ops :: struct {
	write:   proc(ctx: rawptr, fd: c.int, data: []u8) -> (n: int, err: posix.Errno),
	wait:    proc(ctx: rawptr, fd: c.int, ms: int),
	stopped: proc(ctx: rawptr) -> bool,
	blocked: proc(ctx: rawptr), // once, when another write holds the gate
	ctx:     rawptr, // lifetime: the test's, for the one call
	signals: ^Signal_Share, // lifetime: the test's, as ctx; nil is the process's
	streams: ^Stream_Gate, // lifetime: the test's, as ctx; nil is the process's
}

@(private)
output_write :: proc(ops: Write_Ops, fd: c.int, data: []u8) -> (int, posix.Errno) {
	if ops.write != nil {return ops.write(ops.ctx, fd, data)}
	n := cli_write(fd, raw_data(data), c.size_t(len(data)))
	return int(n), n < 0 ? posix.errno() : .NONE
}

@(private)
output_wait :: proc(ops: Write_Ops, fd: c.int, ms: int) {
	if ops.wait != nil {
		ops.wait(ops.ctx, fd, ms)
		return
	}
	p := Pollfd{fd = fd, events = POLLOUT}
	_ = output_poll(&p, 1, c.int(ms))
}

@(private)
output_stopped :: proc(ops: Write_Ops) -> bool {
	if ops.stopped != nil {return ops.stopped(ops.ctx)}
	return sigint_latched()
}

// The loop on a descriptor that is already nonblocking, under one deadline. A stop ends
// a result before its next write, the first included. It ends a diagnostic only where
// the write would have to wait.
@(private)
write_until :: proc(fd: c.int, data: []u8, budget: time.Duration, kind: Output_Kind, ops: Write_Ops) -> bool {
	start := time.tick_now()
	done := 0
	for done < len(data) {
		left := budget - time.tick_since(start)
		if left <= 0 {return false}
		if kind == .Result && output_stopped(ops) {return false}
		n, err := output_write(ops, fd, data[done:])
		if n > 0 {
			done += n
			continue
		}
		if n == 0 {return false}
		#partial switch err {
		case .EINTR: // the deadline above bounds a storm
		case .EAGAIN:
			if output_stopped(ops) {return false}
			ms := int((left + time.Millisecond - 1) / time.Millisecond)
			output_wait(ops, fd, min(ms, OUTPUT_STEP_MS))
		case:
			return false
		}
	}
	return true
}

@(private)
flags_restore :: proc(fd: c.int, flags: c.int) -> bool {
	for _ in 0 ..< RESTORE_TRIES {
		if posix.fcntl(posix.FD(fd), .SETFL, flags) >= 0 {return true}
		if posix.errno() != .EINTR {return false}
	}
	return false
}

// All of data, or false: a partial write, a stall past the budget, a lost reader, a
// stop (see write_until) or a failed restoration. Nothing is retried after a failure.
// The budget includes the wait for another write to finish.
@(private)
write_bounded :: proc(fd: c.int, data: []u8, budget: time.Duration, kind: Output_Kind, ops := Write_Ops{}) -> bool {
	start := time.tick_now()
	share := ops.signals if ops.signals != nil else &process_signals
	gate := ops.streams if ops.streams != nil else &process_streams
	// Without that protection nothing is changed or written.
	held, ok := signals_acquire(share, GUARDED_ALL)
	if !ok {return false}
	ok = stream_enter(gate, start, budget, kind, ops)
	if ok {
		flags := c.int(posix.fcntl(posix.FD(fd), .GETFL))
		ok = flags >= 0 && posix.fcntl(posix.FD(fd), .SETFL, flags | O_NONBLOCK) >= 0
		if ok {
			ok = write_until(fd, data, budget - time.tick_since(start), kind, ops)
			if !flags_restore(fd, flags) {ok = false}
		}
		stream_leave(gate)
	}
	if !signals_release(share, held) {ok = false}
	return ok
}
