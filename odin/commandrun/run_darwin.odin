package commandrun

// The noko side of one command: start the guard, send the request, keep the
// head of the output and decide the end.

import "core:mem"
import "../../vendor/miko/process"

Run_Status :: enum u8 {Not_Launched, Ended, Cancelled, Lost}
// hello_ms bounds the guard's greeting, before which the program cannot start.
Limits :: struct {timeout_ms, grace_ms, hello_ms: u64}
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
	out:      ^Capture,
}

@(private)
take_frame :: proc(l: ^Link, f: Frame) {
	switch f.tag {
	case 'H':
		if l.hello || string(f.data) != HELLO {l.broken = true} else {l.hello = true}
	case 'O':
		if !l.hello || l.ended {l.broken = true} else {capture_add(l.out, f.data)}
	case 'X':
		e, ok := decode_end(f.data)
		if !l.hello || l.ended || !ok {l.broken = true} else {l.end, l.ended = e, true}
	case:
		l.broken = true
	}
}

// One bounded read of whatever the guard sent.
@(private)
pump :: proc(l: ^Link) {
	buf: [FRAME_HEAD + FRAME_MAX]u8
	n, status, _ := process.read_some(&l.child, buf[:])
	#partial switch status {
	case .Eof, .Failed:
		l.broken = true
		return
	}
	data := buf[:n]
	for len(data) > 0 && !l.broken {
		used, frame, state := frame_push(&l.reader, data)
		data = data[used:]
		switch state {
		case .Need_More:
		case .Ready: take_frame(l, frame)
		case .Bad: l.broken = true
		}
	}
}

@(private)
release :: proc(l: ^Link) -> bool {
	res := process.shutdown(&l.child, .Running, {grace_ms = RELEASE_GRACE_MS, reap_ms = RELEASE_REAP_MS}, {})
	return res.reaped && !res.lost && !res.reap_failed
}

// Runs one command under a guard started from the program at `guard`. out keeps
// the captured output. A result is returned only after a complete end frame, or
// a stop decided here, and a confirmed reap; otherwise the attempt is Lost.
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
	out.n, out.total = 0, 0
	size, sized := request_size(r)
	if !sized || guard == "" || len(guard) > MAX_PATH {return {}, .Not_Launched}
	message, merr := make([]u8, FRAME_HEAD + size, a)
	if merr != nil {return {}, .Not_Launched}
	defer {
		mem.zero_explicit(raw_data(message), len(message))
		delete(message, a)
	}
	head: [FRAME_HEAD]u8
	frame_head(&head, 'R', size)
	copy(message, head[:])
	if n, ok := encode_request(message[FRAME_HEAD:], r); !ok || n != size {return {}, .Not_Launched}

	path: [MAX_PATH + 1]u8
	copy(path[:], guard)
	verb := cstring(GUARD_VERB)
	argv := [3]cstring{cstring(raw_data(path[:])), verb, nil}
	envp := [1]cstring{nil}
	link := Link{out = out}
	launched := process.launch(&link.child, {exe = argv[0], argv = raw_data(argv[:]), envp = raw_data(envp[:]), cwd = "/"})
	if launched.stage != .None {return {}, .Not_Launched}

	started := process.now_ms()
	for !link.hello && !link.broken && process.now_ms() - started < l.hello_ms {
		if cancelled != nil && cancelled(ctx) {break}
		if process.wait_ready(&link.child, false, true, process.POLL_SLICE_MS).stdout_ready {pump(&link)}
	}
	if cancelled != nil && cancelled(ctx) {
		return {}, .Cancelled if release(&link) else .Lost
	}
	if !link.hello || link.broken {
		// The request was never sent, so the program certainly did not run.
		release(&link)
		return {}, .Not_Launched
	}

	sent := 0
	stopping, timed_out := false, false
	stop_frame: [FRAME_HEAD]u8
	frame_head(&stop_frame, 'T', 0)
	stop_sent := 0
	begun := process.now_ms()
	stopped_at: u64
	for !link.ended && !link.broken {
		if !stopping {
			over := process.now_ms() - begun >= l.timeout_ms
			if over || cancelled != nil && cancelled(ctx) {
				stopping, timed_out = true, over
				stopped_at = process.now_ms()
				// A partly sent request cannot be followed by a frame; closing
				// the pipe in release ends the guard instead.
				if sent < len(message) {break}
			}
		} else if process.now_ms() - stopped_at >= l.grace_ms + STOP_MARGIN_MS {
			break
		}
		want_in := sent < len(message) || stopping && stop_sent < len(stop_frame)
		ready := process.wait_ready(&link.child, want_in, true, process.POLL_SLICE_MS)
		if ready.stdout_ready {pump(&link)}
		if ready.stdin_ready {
			data := message[sent:] if sent < len(message) else stop_frame[stop_sent:]
			n, state, _ := process.write_some(&link.child, data)
			if state == .Progress {
				if sent < len(message) {sent += n} else {stop_sent += n}
			} else if state == .Broken_Pipe || state == .Failed {
				sent, stop_sent = len(message), len(stop_frame)
				// The end frame may still be waiting to be read.
				for !link.ended && !link.broken {
					if !process.wait_ready(&link.child, false, true, process.POLL_SLICE_MS).stdout_ready {break}
					pump(&link)
				}
				if !link.ended {link.broken = true}
			}
		}
	}
	natural := link.ended && !stopping
	reaped := release(&link)
	if !reaped {return {}, .Lost}
	if natural {return link.end, .Ended}
	if stopping {
		if timed_out {return {kind = .Timed_Out, timeout_ms = l.timeout_ms}, .Ended}
		return {}, .Cancelled
	}
	return {}, .Lost
}
