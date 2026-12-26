#+test
#+build darwin
package commandrun

import "core:testing"
import "../../vendor/miko/process"

// A guard on a scripted clock: the runner's decisions and writes are the
// production ones, only the pipes and the time are replaced.
@(private = "file")
Wire :: struct {
	now:         u64,
	deadline:    u64, // of the budget, zero for an ordinary command
	lose_at:     u64, // the budget's clock is lost from here on, zero is never
	hello_at:    u64,
	end_at:      u64, // when the end frame arrives, zero is never
	writable_at: u64,
	chunk:       int, // bytes one write takes
	write_takes: u64,
	reaps:       bool,
	breaks:      bool, // every write finds the pipe broken
	payload:     [END_SIZE]u8, // of the end frame, zero is Exited with code 0
	hello_read:  bool,
	end_read:    bool,
	launches:    int,
	releases:    int,
	overwaited:  bool, // a wait was longer than what was left of the budget
	sent:        [256]u8,
	n:           int,
}

@(private = "file")
wire_left :: proc(ctx: rawptr) -> (u64, bool) {
	// lifetime: ctx is the Wire of the calling test, as for every proc below.
	w := (^Wire)(ctx)
	if w.lose_at != 0 && w.now >= w.lose_at || w.now >= w.deadline {return 0, false}
	return w.deadline - w.now, true
}

@(private = "file")
wire_port :: proc(w: ^Wire) -> Port {
	return {
		ctx = w,
		launch = proc(ctx: rawptr, child: ^process.Child, spec: process.Launch_Spec) -> bool {
			(^Wire)(ctx).launches += 1
			return true
		},
		now = proc(ctx: rawptr) -> u64 {return (^Wire)(ctx).now},
		wait = proc(ctx: rawptr, child: ^process.Child, want_in: bool, ms: u64) -> (ready: process.Ready) {
			w := (^Wire)(ctx)
			if w.deadline != 0 && w.now < w.deadline && ms > w.deadline - w.now {w.overwaited = true}
			until := w.now + ms
			switch {
			case !w.hello_read && w.hello_at <= until:
				w.now, ready.stdout_ready = max(w.now, w.hello_at), true
			case !w.end_read && w.end_at != 0 && w.end_at <= until:
				w.now, ready.stdout_ready = max(w.now, w.end_at), true
			case want_in && w.writable_at <= until:
				w.now, ready.stdin_ready = max(w.now, w.writable_at), true
			case:
				w.now = until
			}
			return
		},
		read = proc(ctx: rawptr, child: ^process.Child, buf: []u8) -> (int, process.Io_Status) {
			w := (^Wire)(ctx)
			head: [FRAME_HEAD]u8
			if !w.hello_read {
				w.hello_read = true
				frame_head(&head, 'H', len(HELLO))
				n := copy(buf, head[:])
				hello := HELLO
				return n + copy(buf[n:], transmute([]u8)hello), .Progress
			}
			w.end_read = true
			frame_head(&head, 'X', END_SIZE)
			n := copy(buf, head[:])
			return n + copy(buf[n:], w.payload[:]), .Progress
		},
		write = proc(ctx: rawptr, child: ^process.Child, data: []u8) -> (int, process.Io_Status) {
			w := (^Wire)(ctx)
			if w.breaks {return 0, .Broken_Pipe}
			n := copy(w.sent[w.n:], data[:min(w.chunk, len(data))])
			w.n += n
			w.now += w.write_takes
			return n, .Progress
		},
		release = proc(ctx: rawptr, child: ^process.Child) -> bool {
			w := (^Wire)(ctx)
			w.releases += 1
			return w.reaps
		},
	}
}

// The request frame of {"/bin/true"} in /: u32 argc, one string, cwd, u32 envc
// and an empty stdin, 30 bytes of payload.
@(private = "file")
PAYLOAD :: 4 + (4 + 9) + (4 + 1) + 4 + 4

// Setup, greeting, request and execution share one budget: no request byte
// leaves after it, a late answer is no success, a completed request still gets
// its stop and grace, and an ordinary command keeps its own two timers.
@(test)
a_probe_budget_bounds_every_wait_and_write :: proc(t: ^testing.T) {
	PROBE :: FRAME_HEAD + PROBE_HEAD + PAYLOAD
	PLAIN :: FRAME_HEAD + PAYLOAD
	Row :: struct {
		what:                             string,
		left:                             u64, // zero is no budget
		lose_at, hello_at, end_at, write: u64, // write is writable_at
		chunk:                            int,
		takes:                            u64,
		lost:                             bool,
		status:                           Run_Status,
		kind:                             End_Kind,
		bytes:                            int,
	}
	rows := [?]Row{
		{what = "just in time", left = 4000, hello_at = 4900, end_at = 4999, status = .Ended, kind = .Exited, bytes = PROBE},
		{what = "greeting at the end", left = 4000, hello_at = 5000},
		{what = "one ms, greeting on it", left = 1, hello_at = 1001},
		{what = "one ms, greeting after it", left = 1, hello_at = 1002},
		{what = "clock lost at the greeting", left = 4000, lose_at = 1040, hello_at = 1040},
		{what = "writable at the end", left = 4000, hello_at = 1000, write = 5000, status = .Ended, kind = .Timed_Out},
		{what = "spent between partial writes", left = 4000, hello_at = 1000, chunk = 4, takes = 1000, status = .Ended, kind = .Timed_Out, bytes = 16},
		{what = "answer at the end", left = 4000, hello_at = 1000, end_at = 5000, status = .Ended, kind = .Timed_Out, bytes = PROBE},
		{what = "no answer", left = 4000, hello_at = 1000, status = .Ended, kind = .Timed_Out, bytes = PROBE + FRAME_HEAD},
		{what = "not reaped", left = 4000, hello_at = 1000, end_at = 4000, lost = true, status = .Lost, bytes = PROBE},
		{what = "ordinary command", hello_at = 1040, status = .Ended, kind = .Timed_Out, bytes = PLAIN + FRAME_HEAD},
		{what = "ordinary greeting late", hello_at = 1060},
	}
	argv := [1]string{"/bin/true"}
	for row in rows {
		w := Wire{now = 1000, hello_at = row.hello_at, end_at = row.end_at, writable_at = row.write,
			chunk = row.chunk if row.chunk != 0 else 256, write_takes = row.takes, reaps = !row.lost, lose_at = row.lose_at}
		limits := Limits{timeout_ms = 10000, grace_ms = DEFAULT_GRACE_MS, hello_ms = DEFAULT_HELLO_MS}
		if row.left != 0 {
			w.deadline = 1000 + row.left
			limits.budget = {left = wire_left, ctx = &w}
		} else {
			limits.timeout_ms, limits.hello_ms = 100, 50
		}
		capture: Capture
		end, status := run_with(wire_port(&w), "/bin/noko", {argv = argv[:], cwd = "/"}, limits, nil, nil, &capture, context.allocator)
		testing.expectf(t, status == row.status, "%s: %v", row.what, status)
		if status == .Ended {testing.expectf(t, end.kind == row.kind, "%s: %v", row.what, end.kind)}
		testing.expectf(t, w.n == row.bytes, "%s: %d request bytes", row.what, w.n)
		testing.expectf(t, w.launches == 1 && w.releases == 1, "%s: %d launches, %d releases", row.what, w.launches, w.releases)
		testing.expectf(t, !w.overwaited, "%s: waited past the budget", row.what)
		if w.n >= FRAME_HEAD {
			testing.expectf(t, w.sent[0] == ('P' if row.left != 0 else 'R'), "%s: frame %c", row.what, rune(w.sent[0]))
		}
		if row.left != 0 && w.n >= FRAME_HEAD + PROBE_HEAD {
			// The guard is given the budget's end on its own clock.
			testing.expectf(t, u64(load_u32(w.sent[FRAME_HEAD:])) == w.deadline, "%s: deadline", row.what)
		}
		// Only a completed request is followed by the stop frame.
		stopped := w.n == PROBE + FRAME_HEAD || w.n == PLAIN + FRAME_HEAD
		if stopped {testing.expectf(t, w.sent[w.n - FRAME_HEAD] == 'T', "%s: no stop frame", row.what)}
	}

	// A spent budget starts no guard at all.
	w := Wire{now = 5000, deadline = 5000}
	capture: Capture
	limits := Limits{timeout_ms = 10000, hello_ms = DEFAULT_HELLO_MS, budget = {left = wire_left, ctx = &w}}
	_, status := run_with(wire_port(&w), "/bin/noko", {argv = argv[:], cwd = "/"}, limits, nil, nil, &capture, context.allocator)
	testing.expect_value(t, status, Run_Status.Not_Launched)
	testing.expect_value(t, w.launches, 0)
}

// A guard that declines a complete probe ends it as Timed_Out, even while the
// caller still has time. Nothing else gains that reading.
@(test)
a_declined_probe_is_a_timeout :: proc(t: ^testing.T) {
	PROBE :: FRAME_HEAD + PROBE_HEAD + PAYLOAD
	PLAIN :: FRAME_HEAD + PAYLOAD
	declined: [END_SIZE]u8
	encode_end(&declined, {kind = .Timed_Out})
	testing.expect_value(t, declined, [END_SIZE]u8{3, 0, 0, 0, 0, 0})
	Row :: struct {
		what:            string,
		left, write, at: u64, // left zero is no budget, write is writable_at
		chunk:           int,
		takes:           u64,
		breaks, unreaped: bool,
		payload:         [END_SIZE]u8,
		status:          Run_Status,
		bytes:           int,
	}
	rows := [?]Row{
		{what = "declined", left = 4000, at = 1050, payload = declined, status = .Ended, bytes = PROBE},
		{what = "declined, not reaped", left = 4000, at = 1050, unreaped = true, payload = declined, status = .Lost, bytes = PROBE},
		{what = "ordinary request", at = 1050, payload = declined, status = .Lost, bytes = PLAIN},
		{what = "with a stage", left = 4000, at = 1050, payload = {3, 1, 0, 0, 0, 0}, status = .Lost, bytes = PROBE},
		{what = "with a code", left = 4000, at = 1050, payload = {3, 0, 1, 0, 0, 0}, status = .Lost, bytes = PROBE},
		{what = "with a high code byte", left = 4000, at = 1050, payload = {3, 0, 0, 0, 0, 1}, status = .Lost, bytes = PROBE},
		{what = "unknown kind", left = 4000, at = 1050, payload = {4, 0, 0, 0, 0, 0}, status = .Lost, bytes = PROBE},
		{what = "before any request byte", left = 4000, write = 1040, at = 1010, payload = declined, status = .Lost},
		{what = "within the request", left = 4000, at = 1025, chunk = 4, takes = 30, payload = declined, status = .Lost, bytes = 4},
		{what = "broken pipe", left = 4000, write = 1015, at = 1030, breaks = true, payload = declined, status = .Lost},
	}
	argv := [1]string{"/bin/true"}
	for row in rows {
		w := Wire{now = 1000, hello_at = 1000, end_at = row.at, writable_at = row.write, payload = row.payload,
			chunk = row.chunk if row.chunk != 0 else 256, write_takes = row.takes, breaks = row.breaks, reaps = !row.unreaped}
		limits := Limits{timeout_ms = 10000, grace_ms = DEFAULT_GRACE_MS, hello_ms = DEFAULT_HELLO_MS}
		if row.left != 0 {
			w.deadline = 1000 + row.left
			limits.budget = {left = wire_left, ctx = &w}
		} else {
			limits.timeout_ms, limits.hello_ms = 100, 50
		}
		capture: Capture
		end, status := run_with(wire_port(&w), "/bin/noko", {argv = argv[:], cwd = "/"}, limits, nil, nil, &capture, context.allocator)
		testing.expectf(t, status == row.status, "%s: %v", row.what, status)
		if status == .Ended {
			testing.expectf(t, end.kind == .Timed_Out && end.stage == .None && end.code == 0, "%s: %v", row.what, end)
		}
		testing.expectf(t, w.end_read, "%s: the end was never read", row.what)
		testing.expectf(t, w.now < 1100, "%s: decided only at %d", row.what, w.now)
		testing.expectf(t, w.n == row.bytes, "%s: %d request bytes", row.what, w.n)
		testing.expectf(t, w.launches == 1 && w.releases == 1, "%s: %d launches, %d releases", row.what, w.launches, w.releases)
	}
}

// The probe payload is a nonzero deadline and then exactly an ordinary request.
@(test)
a_probe_payload_is_checked_like_a_request :: proc(t: ^testing.T) {
	argv := [1]string{"/bin/true"}
	body: [PROBE_HEAD + PAYLOAD + 1]u8
	body[0] = 7
	n, ok := encode_request(body[PROBE_HEAD:], {argv = argv[:], cwd = "/"})
	testing.expect(t, ok && n == PAYLOAD)
	r, deadline, decoded := decode_probe(body[:PROBE_HEAD + PAYLOAD], context.allocator)
	defer delete(r.argv)
	defer delete(r.env)
	testing.expect(t, decoded && deadline == 7 && len(r.argv) == 1 && r.argv[0] == "/bin/true" && r.cwd == "/")
	_, _, trailing := decode_probe(body[:], context.allocator)
	_, _, short := decode_probe(body[:PROBE_HEAD - 1], context.allocator)
	body[0] = 0
	_, _, zero := decode_probe(body[:PROBE_HEAD + PAYLOAD], context.allocator)
	testing.expect(t, !trailing && !short && !zero)
}
