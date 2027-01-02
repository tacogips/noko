package pluginrun

// The noko side of one confined program: start the guard, send the request,
// collect its answer and decide the end.

import "core:c"
import "core:mem"
import "core:sys/posix"
import "../../vendor/miko/process"

foreign import pluginrun_libc "system:c"

@(default_calling_convention = "c")
foreign pluginrun_libc {
	@(private, link_name = "_NSGetExecutablePath")
	pr_exe_path :: proc(buf: [^]u8, size: ^u32) -> c.int ---
}

@(private)
HELLO_MS :: 10_000
// How long after the program's own limit noko waits for the answer.
@(private)
MARGIN_MS :: 30_000
// After the guard's stdin is closed. The sandbox needs at most 2.7 seconds.
@(private)
CLOSE_MS :: 10_000
@(private)
TERM_MS :: 10_000
@(private)
REAP_MS :: 5_000

Cancel_Check :: #type proc(ctx: rawptr) -> bool

// The resolved path of the running program, "" when it cannot be named.
self_path :: proc(buf: ^[1100]u8) -> string {
	raw: [1100]u8
	size := u32(len(raw) - 1)
	if pr_exe_path(raw_data(raw[:]), &size) != 0 {return ""}
	if posix.realpath(cstring(raw_data(raw[:])), raw_data(buf[:])) == nil {return ""}
	return string(cstring(raw_data(buf[:])))
}

@(private)
Link :: struct {
	child:  process.Child,
	reader: Reader,
	seen:   Seen,
	hello:  bool,
	broken: bool, // a bad or unexpected message, or a failed read
	begun:  u64, // when the greeting arrived
	output: []u8, // lifetime: the reader's body buffer
}

@(private)
take_message :: proc(l: ^Link, tag: u8, body: []u8) {
	switch tag {
	case 'H':
		if l.hello || string(body) != HELLO {
			l.broken = true
			return
		}
		l.hello = true
		l.begun = process.now_ms()
	case 'G':
		if !l.hello || l.seen.started {l.broken = true} else {l.seen.started = true}
	case 'E':
		end, output, ok := decode_end(body)
		if !l.hello || !ok {
			l.broken = true
			return
		}
		l.seen.end, l.seen.ended, l.output = end, true, output
	case:
		l.broken = true
	}
}

// One bounded read of whatever the guard sent.
@(private)
pump :: proc(l: ^Link) {
	chunk: [8192]u8
	n, status, _ := process.read_some(&l.child, chunk[:])
	#partial switch status {
	case .Eof:
		l.seen.eof = true
		return
	case .Failed:
		l.broken = true
		return
	}
	data := chunk[:n]
	for len(data) > 0 && !l.broken && !l.seen.ended {
		used, tag, body, state := reader_push(&l.reader, data)
		data = data[used:]
		switch state {
		case .Need_More:
		case .Ready: take_message(l, tag, body)
		case .Bad: l.broken = true
		}
	}
}

// Sends the message and waits for the end. Closing the guard's stdin is the
// only way to stop it.
@(private)
exchange :: proc(l: ^Link, message: []u8, timeout_ms: u64, cancelled: Cancel_Check, ctx: rawptr) {
	sent := 0
	closed, write_failed := false, false
	closed_at: u64
	started_at := process.now_ms()
	for !l.seen.ended && !l.broken && !l.seen.eof {
		now := process.now_ms()
		if !l.seen.stop_asked && cancelled != nil && cancelled(ctx) {l.seen.stop_asked = true}
		if !l.hello {
			if l.seen.stop_asked || now - started_at >= HELLO_MS {break}
		} else if !closed {
			if l.seen.stop_asked || now - l.begun >= timeout_ms + MARGIN_MS {
				process.close_stdin(&l.child)
				closed, closed_at = true, now
			}
		} else if now - closed_at >= CLOSE_MS {
			break
		}
		want_in := l.hello && !closed && !write_failed && sent < len(message)
		ready := process.wait_ready(&l.child, want_in, true, process.POLL_SLICE_MS)
		if ready.stdout_ready {pump(l)}
		if want_in && ready.stdin_ready {
			n, state, _ := process.write_some(&l.child, message[sent:])
			#partial switch state {
			case .Progress: sent += n
			case .Broken_Pipe, .Failed: write_failed = true
			}
		}
		l.seen.sent = sent == len(message)
	}
}

// Runs one program under a guard started from the program at `guard`. output is
// allocated with a, and only for Ended with Exited and code 0. The caller
// deletes it.
run :: proc(guard: string, r: Request, cancelled: Cancel_Check, ctx: rawptr, a: mem.Allocator) -> (output: []u8, end: End, status: Status) {
	size, sized := request_size(r)
	if !sized || len(guard) == 0 || len(guard) > MAX_PATH {return nil, {}, .Not_Started}
	if cancelled != nil && cancelled(ctx) {return nil, {}, .Cancelled}
	message, message_err := make([]u8, MESSAGE_HEAD + size, a)
	if message_err != nil {return nil, {}, .Not_Started}
	defer {
		mem.zero_explicit(raw_data(message), len(message))
		delete(message, a)
	}
	body, body_err := make([]u8, END_HEAD + MAX_OUTPUT, a)
	if body_err != nil {return nil, {}, .Not_Started}
	defer {
		mem.zero_explicit(raw_data(body), len(body))
		delete(body, a)
	}
	head: [MESSAGE_HEAD]u8
	message_head(&head, 'R', size)
	copy(message, head[:])
	if n, ok := encode_request(message[MESSAGE_HEAD:], r); !ok || n != size {return nil, {}, .Not_Started}

	path: [MAX_PATH + 1]u8
	copy(path[:], guard)
	verb := cstring(GUARD_VERB)
	argv := [3]cstring{cstring(raw_data(path[:])), verb, nil}
	envp := [1]cstring{nil}
	link := Link{reader = {body = body}}
	launched := process.launch(&link.child, {exe = argv[0], argv = raw_data(argv[:]), envp = raw_data(envp[:]), cwd = "/"})
	if launched.stage != .None {return nil, {}, .Not_Started}
	link.seen.launched = true

	exchange(&link, message, r.timeout_ms, cancelled, ctx)
	// The answer was read first: the shutdown closes the pipe unread.
	done := process.shutdown(&link.child, .Running, {grace_ms = TERM_MS, reap_ms = REAP_MS}, {})
	link.seen.reaped = done.reaped && !done.lost && !done.reap_failed

	decided := verdict(link.seen)
	if decided != .Ended {return nil, {}, decided}
	if link.seen.end.kind != .Exited || link.seen.end.code != 0 {return nil, link.seen.end, .Ended}
	kept, kept_err := make([]u8, len(link.output), a)
	// The program ran, so running out of memory here is a lost attempt.
	if kept_err != nil {return nil, {}, .Lost}
	copy(kept, link.output)
	return kept, link.seen.end, .Ended
}
