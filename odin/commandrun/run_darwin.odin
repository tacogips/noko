package commandrun

// The noko side of one command: start the guard, send the request, keep the
// head of the output and decide the end.

import "core:mem"
import "../../vendor/miko/process"

Run_Status :: enum u8 {Not_Launched, Ended, Cancelled, Lost}
// The time a probe has left, asked by a runner that must not act past it. The
// zero value is no budget. left answers at least one millisecond, or false for
// good once the time is spent or its clock is lost or goes back.
// lifetime: ctx is the caller's and is borrowed until run returns.
Budget :: struct {
	left: proc(ctx: rawptr) -> (ms: u64, ok: bool),
	ctx:  rawptr,
}
// hello_ms bounds the guard's greeting, before which the program cannot start.
// budget, when set, bounds setup, greeting, request and execution together. It
// does not bound the stop, shutdown and reap of a completed request.
Limits :: struct {timeout_ms, grace_ms, hello_ms: u64, budget: Budget}
DEFAULT_HELLO_MS :: 10000
Cancel_Check :: #type proc(ctx: rawptr) -> bool

@(private)
RELEASE_GRACE_MS :: 500
@(private)
RELEASE_REAP_MS :: 5000
@(private)
STOP_MARGIN_MS :: 1000

@(private)
Link :: struct {
	child:    process.Child,
	reader:   Frame_Reader,
	hello:    bool,
	ended:    bool, // a complete 'X' frame arrived
	end:      End,
	broken:   bool, // end of stream or a bad frame
	probe:    bool, // the request is a probe, which the guard may decline
	written:  bool, // the last write of the request succeeded
	out:      ^Capture,
}

@(private)
take_frame :: proc(l: ^Link, f: Frame) {
	switch f.tag {
	case 'H':
		if l.hello || string(f.data) != HELLO {l.broken = true} else {l.hello = true}
	case 'O':
		if !l.hello {l.broken = true} else {capture_add(l.out, f.data)}
	case 'X':
		e: End
		ok: bool
		if l.probe {e, ok = decode_probe_end(f.data)} else {e, ok = decode_end(f.data)}
		if !l.hello || !ok {l.broken = true} else {l.end, l.ended = e, true}
	case:
		l.broken = true
	}
}

// What the runner does to its guard. A test replaces all of it with a script.
// lifetime: ctx is the caller's and is borrowed until run_with returns.
@(private)
Port :: struct {
	ctx:     rawptr,
	launch:  proc(ctx: rawptr, child: ^process.Child, spec: process.Launch_Spec) -> bool,
	now:     proc(ctx: rawptr) -> u64, // monotonic ms on the guard's clock
	wait:    proc(ctx: rawptr, child: ^process.Child, want_in: bool, ms: u64) -> process.Ready,
	read:    proc(ctx: rawptr, child: ^process.Child, buf: []u8) -> (int, process.Io_Status),
	write:   proc(ctx: rawptr, child: ^process.Child, data: []u8) -> (int, process.Io_Status),
	release: proc(ctx: rawptr, child: ^process.Child) -> bool, // true once reaped
}

@(private)
system_port :: proc() -> Port {
	return {
		launch = proc(_: rawptr, child: ^process.Child, spec: process.Launch_Spec) -> bool {
			return process.launch(child, spec).stage == .None
		},
		now = proc(_: rawptr) -> u64 {return process.now_ms()},
		wait = proc(_: rawptr, child: ^process.Child, want_in: bool, ms: u64) -> process.Ready {
			return process.wait_ready(child, want_in, true, ms)
		},
		read = proc(_: rawptr, child: ^process.Child, buf: []u8) -> (int, process.Io_Status) {
			n, status, _ := process.read_some(child, buf)
			return n, status
		},
		write = proc(_: rawptr, child: ^process.Child, data: []u8) -> (int, process.Io_Status) {
			n, status, _ := process.write_some(child, data)
			return n, status
		},
		release = proc(_: rawptr, child: ^process.Child) -> bool {
			res := process.shutdown(child, .Running, {grace_ms = RELEASE_GRACE_MS, reap_ms = RELEASE_REAP_MS}, {})
			return res.reaped && !res.lost && !res.reap_failed
		},
	}
}

// ms, cut to what is left of the budget. false once the budget is spent.
@(private)
within :: proc(b: Budget, ms: u64) -> (u64, bool) {
	if b.left == nil {return ms, true}
	left, ok := b.left(b.ctx)
	if !ok || left == 0 {return 0, false}
	return min(ms, left), true
}

// The longest one wait for a sent request may last: a poll slice, what is left
// of the current phase and, until a stop, what is left of the budget.
@(private)
wait_bound :: proc(l: Limits, stopping: bool, elapsed: u64) -> (u64, bool) {
	if stopping {return min(process.POLL_SLICE_MS, process.remaining_ms(l.grace_ms + STOP_MARGIN_MS, elapsed)), true}
	return within(l.budget, min(process.POLL_SLICE_MS, process.remaining_ms(l.timeout_ms, elapsed)))
}

// One bounded read of whatever the guard sent.
@(private)
pump :: proc(port: Port, l: ^Link) {
	buf: [FRAME_HEAD + FRAME_MAX]u8
	n, status := port.read(port.ctx, &l.child, buf[:])
	#partial switch status {
	case .Eof, .Failed:
		l.broken = true
		return
	}
	data := buf[:n]
	for len(data) > 0 && !l.broken {
		// A guard answers only a request written whole, and nothing follows its
		// end frame: not one byte, of a whole frame or of a partial one.
		if l.hello && !l.written || l.ended {
			l.broken = true
			break
		}
		used, frame, state := frame_push(&l.reader, data)
		data = data[used:]
		switch state {
		case .Need_More:
		case .Ready: take_frame(l, frame)
		case .Bad: l.broken = true
		}
	}
}

// Whether a sent or half-sent request must stop now, and whether that stop is a
// timeout. A cancellation of the caller outranks a spent budget, not an expired
// command.
@(private)
stop_due :: proc(port: Port, l: Limits, begun: u64, cancelled: Cancel_Check, ctx: rawptr) -> (stop, timed_out: bool) {
	_, funded := within(l.budget, 1)
	over := port.now(port.ctx) - begun >= l.timeout_ms
	cancel := !over && cancelled != nil && cancelled(ctx)
	return over || cancel || !funded, over || !cancel
}

// Runs one command under a guard started from the program at `guard`. out keeps
// the captured output. A result is returned only after a complete end frame, or
// a stop decided here, and a confirmed reap; otherwise the attempt is Lost. A
// guard that was launched and not reaped is Lost, also when nothing was sent.
// The end frame counts only for a request written whole, as the last byte of its
// read, on a link that never broke.
// No request byte leaves after a cancellation, the timeout or the budget that was
// seen immediately before its write. With a budget the guard is told not
// to start the program past it, and an answer that arrives late is Timed_Out.
// These are decisions of this process and the guard, not a bound on scheduling
// by the system or on the time run takes to return.
run :: proc(
	guard: string,
	r: Request,
	l: Limits,
	cancelled: Cancel_Check,
	ctx: rawptr,
	out: ^Capture,
	a: mem.Allocator,
) -> (
	end: End,
	status: Run_Status,
) {
	return run_with(system_port(), guard, r, l, cancelled, ctx, out, a)
}

@(private)
run_with :: proc(
	port: Port,
	guard: string,
	r: Request,
	l: Limits,
	cancelled: Cancel_Check,
	ctx: rawptr,
	out: ^Capture,
	a: mem.Allocator,
) -> (
	end: End,
	status: Run_Status,
) {
	out.n, out.total = 0, 0
	size, sized := request_size(r)
	if !sized || guard == "" || len(guard) > MAX_PATH {return {}, .Not_Launched}
	// A probe request carries its deadline for the guard, on the guard's clock.
	// That clock is read before the budget, so the deadline is never late.
	tag, extra, deadline := u8('R'), 0, u64(0)
	if r.pin != (Directory_Pin{}) {
		if l.budget.left != nil {return {}, .Not_Launched}
		pin_bytes, valid := pin_prefix_size(r)
		if !valid || pin_bytes > MAX_REQUEST-size {return {}, .Not_Launched}
		tag, extra = 'C', pin_bytes
	} else if l.budget.left != nil {
		now := port.now(port.ctx)
		left, ok := l.budget.left(l.budget.ctx)
		if !ok || left == 0 || now == 0 || left > max(u64) - now {return {}, .Not_Launched}
		tag, extra, deadline = 'P', PROBE_HEAD, now + left
	}
	message, merr := make([]u8, FRAME_HEAD + extra + size, a)
	if merr != nil {return {}, .Not_Launched}
	defer {
		mem.zero_explicit(raw_data(message), len(message))
		delete(message, a)
	}
	head: [FRAME_HEAD]u8
	frame_head(&head, tag, extra + size)
	copy(message, head[:])
	if tag == 'C' {
		write_pin(message[FRAME_HEAD:FRAME_HEAD+extra],r.pin)
	} else if tag == 'P' {
		store_u32(message[FRAME_HEAD:], u32(deadline))
		store_u32(message[FRAME_HEAD + 4:], u32(deadline >> 32))
	}
	if n, ok := encode_request(message[FRAME_HEAD + extra:], r); !ok || n != size {return {}, .Not_Launched}

	path: [MAX_PATH + 1]u8
	copy(path[:], guard)
	verb := cstring(GUARD_VERB)
	argv := [3]cstring{cstring(raw_data(path[:])), verb, nil}
	envp := [1]cstring{nil}
	link := Link{out = out, probe = tag == 'P'}
	// Setup is charged too: nothing starts on a spent budget.
	if _, ok := within(l.budget, 1); !ok {return {}, .Not_Launched}
	if !port.launch(port.ctx, &link.child, {exe = argv[0], argv = raw_data(argv[:]), envp = raw_data(envp[:]), cwd = "/"}) {
		return {}, .Not_Launched
	}

	started := port.now(port.ctx)
	// The first true answer is kept: a later poll may not repeat it.
	seen_cancel := false
	for !link.hello && !link.broken {
		elapsed := port.now(port.ctx) - started
		if elapsed >= l.hello_ms {break}
		if cancelled != nil && cancelled(ctx) {
			seen_cancel = true
			break
		}
		bound, ok := within(l.budget, min(process.POLL_SLICE_MS, l.hello_ms - elapsed))
		if !ok {break}
		if port.wait(port.ctx, &link.child, false, bound).stdout_ready {pump(port, &link)}
	}
	if seen_cancel || cancelled != nil && cancelled(ctx) {
		return {}, .Cancelled if port.release(port.ctx, &link.child) else .Lost
	}
	_, in_time := within(l.budget, 1)
	if !link.hello || link.broken || !in_time {
		// The request was never sent, so the program certainly did not run. Only a
		// reaped guard proves that nothing of the attempt is left.
		if !port.release(port.ctx, &link.child) {return {}, .Lost}
		return {}, .Not_Launched
	}

	sent := 0
	stopping, timed_out := false, false
	stop_frame: [FRAME_HEAD]u8
	frame_head(&stop_frame, 'T', 0)
	stop_sent := 0
	begun := port.now(port.ctx)
	stopped_at: u64
	for !link.ended && !link.broken {
		if !stopping {
			if stop, as_timeout := stop_due(port, l, begun, cancelled, ctx); stop {
				stopping, timed_out = true, as_timeout
				stopped_at = port.now(port.ctx)
				// A partly sent request cannot be followed by a frame; closing
				// the pipe in release ends the guard instead.
				if sent < len(message) {break}
			}
		} else if port.now(port.ctx) - stopped_at >= l.grace_ms + STOP_MARGIN_MS {
			break
		}
		want_in := sent < len(message) || stopping && stop_sent < len(stop_frame)
		bound, ok := wait_bound(l, stopping, port.now(port.ctx) - (stopped_at if stopping else begun))
		if !ok {continue} // spent: the top of the loop decides
		ready := port.wait(port.ctx, &link.child, want_in, bound)
		if ready.stdout_ready {pump(port, &link)}
		if link.broken {continue} // nothing more is written to a broken link
		if ready.stdin_ready {
			sending := sent < len(message)
			// The wait can outlast a cancellation, the timeout or the budget, so
			// each request write asks again, the last one included. The request
			// is then not whole: no stop frame can follow it.
			if sending {
				if stop, as_timeout := stop_due(port, l, begun, cancelled, ctx); stop {
					stopping, timed_out = true, as_timeout
					break
				}
			}
			data := message[sent:] if sending else stop_frame[stop_sent:]
			n, state := port.write(port.ctx, &link.child, data)
			if state == .Progress {
				if sending {
					sent += n
					link.written = sent == len(message)
				} else {
					stop_sent += n
				}
			} else if state == .Broken_Pipe || state == .Failed {
				sent, stop_sent = len(message), len(stop_frame)
				// The end frame may still be waiting to be read.
				for !link.ended && !link.broken {
					left, funded := wait_bound(l, stopping, port.now(port.ctx) - (stopped_at if stopping else begun))
					if !funded || left == 0 {break}
					if !port.wait(port.ctx, &link.child, false, left).stdout_ready {break}
					pump(port, &link)
				}
				if !link.ended {link.broken = true}
			}
		}
	}
	natural := link.ended && !link.broken && !stopping
	reaped := port.release(port.ctx, &link.child)
	if !reaped {return {}, .Lost}
	if natural {
		if tag == 'C' && link.end == PIN_REFUSED {return {}, .Not_Launched}
		// A late answer is no success.
		if _, funded := within(l.budget, 1); !funded {return {kind = .Timed_Out, timeout_ms = l.timeout_ms}, .Ended}
		answer := link.end
		if answer.kind == .Timed_Out {answer.timeout_ms = l.timeout_ms}
		return answer, .Ended
	}
	if stopping {
		if timed_out {return {kind = .Timed_Out, timeout_ms = l.timeout_ms}, .Ended}
		return {}, .Cancelled
	}
	return {}, .Lost
}
