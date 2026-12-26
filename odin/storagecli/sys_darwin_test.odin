#+build darwin
#+test
package storagecli

// The grant probe with replaced system calls, alone and at the two points where it
// guards an effect: before the start frame and before a result is shown.

import "core:c"
import "core:sys/posix"
import "core:testing"
import "core:time"
import storage "../storage"

@(private = "file")
Answer :: struct {
	n:   int,
	err: posix.Errno,
}

// The answers of a probe in order; the last of each list repeats.
@(private = "file")
Script :: struct {
	polls, reads: []Answer,
	polled, read: int,
}

@(private = "file")
script_poll :: proc(ctx: rawptr, _: posix.FD) -> (int, posix.Errno) {
	s := (^Script)(ctx) // lifetime: the Script of the test
	a := s.polls[min(s.polled, len(s.polls) - 1)]
	s.polled += 1
	return a.n, a.err
}

@(private = "file")
script_read :: proc(ctx: rawptr, _: posix.FD) -> (int, posix.Errno) {
	s := (^Script)(ctx) // lifetime: the Script of the test
	a := s.reads[min(s.read, len(s.reads) - 1)]
	s.read += 1
	return a.n, a.err
}

@(private = "file")
Probed :: struct {
	name:         string,
	polls, reads: []Answer,
	quiet:        bool,
}

@(private = "file")
QUIET := []Answer{{0, .NONE}}
@(private = "file")
BROKEN := []Answer{{-1, .EBADF}}
@(private = "file")
READY := []Answer{{1, .NONE}}
@(private = "file")
INTERRUPTED_THEN_EOF := []Answer{{-1, .EINTR}, {0, .NONE}}

unconfirmed_silence_closes_authority :: proc(t: ^testing.T) {
	d := deadline_after(time.Minute)
	for row in ([]Probed {
		{"quiet", {{0, .NONE}}, {{0, .NONE}}, true},
		{"interrupted poll, then quiet", {{-1, .EINTR}, {0, .NONE}}, {{0, .NONE}}, true},
		{"interrupted read, then quiet", {{1, .NONE}, {0, .NONE}}, {{-1, .EINTR}}, true},
		{"failed poll", {{-1, .EBADF}}, {{0, .NONE}}, false},
		{"interrupted read, then end of stream", {{1, .NONE}}, {{-1, .EINTR}, {0, .NONE}}, false},
		{"control byte", {{1, .NONE}}, {{1, .NONE}}, false},
		{"failed read", {{1, .NONE}}, {{-1, .EIO}}, false},
		{"always interrupted", {{-1, .EINTR}}, {{0, .NONE}}, false},
		{"always ready and empty", {{1, .NONE}}, {{-1, .EAGAIN}}, false},
	}) {
		script := Script{polls = row.polls, reads = row.reads}
		ch := Channel{poll = script_poll, read = script_read, ctx = &script}
		testing.expect(t, channel_quiet(ch, d) == row.quiet, row.name)
		testing.expect(t, script.polled <= PROBE_TRIES, row.name)
	}
	script := Script{polls = QUIET, reads = QUIET}
	spent := Channel{poll = script_poll, read = script_read, ctx = &script}
	testing.expect(t, !channel_quiet(spent, deadline_after(0)), "no time left")

	the_one_argument_probe_is_the_checked_one(t)
	delivery_is_bounded_and_restores_flags(t)
	refused_setup_leaks_nothing(t)
	no_start_without_confirmed_silence(t)
	no_result_without_confirmed_silence(t)
	the_put_body_is_owned_whole(t)
	a_refused_allocation_is_not_a_bad_reply(t)
}

// The call without a deadline, on real descriptors.
@(private = "file")
the_one_argument_probe_is_the_checked_one :: proc(t: ^testing.T) {
	ends: [2]posix.FD
	if !testing.expect(t, posix.pipe(&ends) == .OK, "pipe") {
		return
	}
	defer posix.close(ends[0])
	testing.expect(t, channel_quiet(ends[0]), "a silent open channel")
	byte := [1]u8{'x'}
	testing.expect(t, posix.write(ends[1], &byte[0], 1) == 1, "write")
	testing.expect(t, !channel_quiet(ends[0]), "a control byte")
	// The byte was consumed by the probe; only the end of the stream is left.
	posix.close(ends[1])
	testing.expect(t, !channel_quiet(ends[0]), "end of stream")
	testing.expect(t, !channel_quiet(posix.FD(-1)), "no descriptor")
}

// The scripted calls of one delivery. A positive step accepts that many bytes, zero
// and negative ones are the answer of write; the last step repeats.
@(private = "file")
Delivering :: struct {
	steps:        []Answer,
	at, waits, n: int,
	stopped_from: int, // the number of writes after which a stop is seen, -1 never
	got:          [64]u8,
	// The answers of the flag restoration in order, then .NONE, which really
	// restores; restores counts the calls.
	restore_errs:        []posix.Errno,
	restores:            int,
	// The disposition calls, 1 based; the refused one fails without effect.
	sig_calls, sig_refused: int,
	sig_log:             [8]c.int,
}

@(private = "file")
delivering_ops :: proc(d: ^Delivering) -> Delivery_Ops {
	// lifetime: d is the caller's and outlives the call that takes these.
	return {
		ctx = d,
		write = proc(ctx: rawptr, _: posix.FD, data: []u8) -> (int, posix.Errno) {
			d := (^Delivering)(ctx)
			step := d.steps[min(d.at, len(d.steps) - 1)]
			d.at += 1
			if step.n <= 0 {
				return step.n, step.err
			}
			k := copy(d.got[d.n:], data[:min(step.n, len(data))])
			d.n += k
			return k, .NONE
		},
		wait = proc(ctx: rawptr, _: posix.FD, _: int) {
			(^Delivering)(ctx).waits += 1
			time.sleep(time.Millisecond)
		},
		stopped = proc(ctx: rawptr) -> bool {
			d := (^Delivering)(ctx)
			return d.stopped_from >= 0 && d.at >= d.stopped_from
		},
		restore = proc(ctx: rawptr, fd: posix.FD, flags: c.int) -> posix.Errno {
			d := (^Delivering)(ctx)
			d.restores += 1
			if d.restores <= len(d.restore_errs) && d.restore_errs[d.restores - 1] != .NONE {
				return d.restore_errs[d.restores - 1]
			}
			return posix.fcntl(fd, .SETFL, flags) < 0 ? posix.errno() : .NONE
		},
		sigaction = proc(ctx: rawptr, sig: c.int, act, old: ^Sigaction) -> c.int {
			d := (^Delivering)(ctx)
			if d.sig_calls < len(d.sig_log) {
				d.sig_log[d.sig_calls] = sig
			}
			d.sig_calls += 1
			if d.sig_calls == d.sig_refused {
				return -1
			}
			return c_sigaction(sig, act, old)
		},
	}
}

// The disposition of one signal, read without changing it.
@(private = "file")
disposition :: proc(sig: posix.Signal) -> uintptr {
	old: Sigaction
	_ = c_sigaction(c.int(sig), nil, &old)
	return old.handler
}

// XNU marks a descriptor that carried bytes in the flags GETFL answers, and
// SETFL cannot clear the mark. Every other bit is compared.
@(private = "file")
FD_WAS_WRITTEN :: c.int(0x10000)

@(private = "file")
delivery_is_bounded_and_restores_flags :: proc(t: ^testing.T) {
	ends: [2]posix.FD
	if !testing.expect(t, posix.pipe(&ends) == .OK, "pipe") {
		return
	}
	defer posix.close(ends[0])
	defer posix.close(ends[1])
	flags := posix.fcntl(ends[1], .GETFL)
	text := "hello, world"
	data := transmute([]u8)text

	Row :: struct {
		name:         string,
		steps:        []Answer,
		cancellable:  bool,
		stopped_from: int,
		budget:       time.Duration,
		want:         Io,
		got:          string,
		waits:        int, // -1 for any positive number
	}
	for row in ([]Row {
		{"short, interrupted and full", {{2, .NONE}, {-1, .EINTR}, {-1, .EAGAIN}, {3, .NONE}, {100, .NONE}}, true, -1, time.Minute, .Ok, text, 1},
		{"broken after a part", {{2, .NONE}, {-1, .EPIPE}}, true, -1, time.Minute, .Failed, "he", 0},
		{"nothing accepted", {{0, .NONE}}, true, -1, time.Minute, .Failed, "", 0},
		{"no progress", {{-1, .EAGAIN}}, false, -1, 20 * time.Millisecond, .Timeout, "", -1},
		{"stopped result", {{2, .NONE}}, true, 1, time.Minute, .Cancelled, "he", 0},
		{"diagnostic after a stop", {{5, .NONE}, {100, .NONE}}, false, 0, time.Minute, .Ok, text, 0},
		{"blocked diagnostic after a stop", {{-1, .EAGAIN}}, false, 0, time.Minute, .Cancelled, "", 0},
	}) {
		d := Delivering{steps = row.steps, stopped_from = row.stopped_from}
		got := deliver(ends[1], data, deadline_after(row.budget), row.cancellable, delivering_ops(&d))
		testing.expectf(t, got == row.want, "%s: %v", row.name, got)
		testing.expectf(t, string(d.got[:d.n]) == row.got, "%s: wrote %q", row.name, string(d.got[:d.n]))
		testing.expectf(t, row.waits < 0 ? d.waits > 0 : d.waits == row.waits, "%s: %d waits", row.name, d.waits)
		testing.expectf(t, posix.fcntl(ends[1], .GETFL) == flags, "%s: flags changed", row.name)
	}

	restoration_and_protection_are_checked(t, ends[1], data)

	// A real pipe that is full and never read.
	if !testing.expect(t, set_nonblock(ends[1]), "nonblock") {
		return
	}
	filler: [4096]u8
	for posix.write(ends[1], &filler[0], len(filler)) > 0 {}
	for posix.write(ends[1], &filler[0], 1) > 0 {}
	testing.expect(t, posix.fcntl(ends[1], .SETFL, flags) >= 0, "blocking again")
	testing.expect_value(t, deliver(ends[1], data, deadline_after(50 * time.Millisecond), false), Io.Timeout)
	testing.expect(t, posix.fcntl(ends[1], .GETFL) &~ FD_WAS_WRITTEN == flags &~ FD_WAS_WRITTEN, "flags after a timeout")
}

// An interrupted restoration is repeated a bounded number of times, a failed one
// is never a success, and without signal protection nothing changes.
@(private = "file")
restoration_and_protection_are_checked :: proc(t: ^testing.T, fd: posix.FD, data: []u8) {
	before := posix.fcntl(fd, .GETFL)
	handlers := [3]uintptr{disposition(.SIGPIPE), disposition(.SIGINT), disposition(.SIGTERM)}
	interrupted := [RESTORE_TRIES]posix.Errno{}
	for &e in interrupted {
		e = .EINTR
	}

	Row :: struct {
		name:     string,
		steps:    []Answer,
		errs:     []posix.Errno,
		stopped:  int,
		want:     Io,
		restores: int,
		restored: bool,
	}
	all := []Answer{{100, .NONE}}
	for nonblocking in ([]bool{false, true}) {
		flags := nonblocking ? before | O_NONBLOCK : before
		for row in ([]Row {
			{"clean", all, nil, -1, .Ok, 1, true},
			{"interrupted twice", all, {.EINTR, .EINTR}, -1, .Ok, 3, true},
			{"always interrupted", all, interrupted[:], -1, .Failed, RESTORE_TRIES, false},
			{"failed after a whole write", all, {.EBADF}, -1, .Failed, 1, false},
			{"failed after a broken write", {{-1, .EPIPE}}, {.EBADF}, -1, .Failed, 1, false},
			{"failed after a stop", {{2, .NONE}}, {.EBADF}, 1, .Cancelled, 1, false},
			{"restored after an error", {{-1, .EPIPE}}, nil, -1, .Failed, 1, true},
			{"restored after a stop", {{2, .NONE}}, nil, 1, .Cancelled, 1, true},
		}) {
			if !testing.expect(t, posix.fcntl(fd, .SETFL, flags) >= 0, "row setup") {
				return
			}
			d := Delivering{steps = row.steps, stopped_from = row.stopped, restore_errs = row.errs}
			got := deliver(fd, data, deadline_after(time.Minute), true, delivering_ops(&d))
			testing.expectf(t, got == row.want, "%s: %v", row.name, got)
			testing.expectf(t, d.restores == row.restores, "%s: %d restores", row.name, d.restores)
			testing.expectf(t, (posix.fcntl(fd, .GETFL) == (row.restored ? flags : flags | O_NONBLOCK)), "%s: flags", row.name)
			testing.expectf(t, d.sig_calls == 6, "%s: %d disposition calls", row.name, d.sig_calls)
		}
	}
	testing.expect(t, posix.fcntl(fd, .SETFL, before) >= 0, "flags of the fixture")

	// The nth protection is refused: what was replaced is put back and nothing else happens.
	for refused in 1 ..= 3 {
		d := Delivering{steps = {{100, .NONE}}, stopped_from = -1, sig_refused = refused}
		testing.expect_value(t, deliver(fd, data, deadline_after(time.Minute), true, delivering_ops(&d)), Io.Failed)
		testing.expectf(t, d.at == 0 && d.restores == 0, "refusal %d: wrote or changed flags", refused)
		testing.expectf(t, d.sig_calls == refused + (refused - 1), "refusal %d: %d calls", refused, d.sig_calls)
		for i in 0 ..< refused - 1 {
			testing.expect_value(t, d.sig_log[refused + i], d.sig_log[refused - 2 - i])
		}
	}
	testing.expect(t, posix.fcntl(fd, .GETFL) == before, "flags after refusals")
	after := [3]uintptr{disposition(.SIGPIPE), disposition(.SIGINT), disposition(.SIGTERM)}
	testing.expect_value(t, after, handlers)
}

// The system calls of a row's setup, so that each can be refused.
@(private = "file")
Ops :: struct {
	ctx:   rawptr,
	pipe:  proc(ctx: rawptr, ends: ^[2]posix.FD) -> bool,
	write: proc(ctx: rawptr, fd: posix.FD, data: []u8) -> bool,
	fork:  proc(ctx: rawptr) -> posix.pid_t,
	close: proc(ctx: rawptr, fd: posix.FD),
}

@(private = "file")
system_ops :: proc() -> Ops {
	return {
		pipe = proc(_: rawptr, ends: ^[2]posix.FD) -> bool {return posix.pipe(ends) == .OK},
		write = proc(_: rawptr, fd: posix.FD, data: []u8) -> bool {
			return posix.write(fd, raw_data(data), c.size_t(len(data))) == len(data)
		},
		fork = proc(_: rawptr) -> posix.pid_t {
			pid := posix.fork()
			if pid == 0 {
				posix._exit(0)
			}
			return pid
		},
		close = proc(_: rawptr, fd: posix.FD) {posix.close(fd)},
	}
}

// The pipes of one row, in the order they are acquired.
@(private = "file")
CHAN :: 0
@(private = "file")
REQUEST :: 1
@(private = "file")
REPLY :: 2
@(private = "file")
SLUG :: 3
@(private = "file")
CALLER :: 4
@(private = "file")
OUTPUT :: 5

// The only owner of a row's descriptors until they are taken. -1 is not owned.
@(private = "file")
Rig :: struct {
	ops:  Ops,
	ends: [6][2]posix.FD,
}

@(private = "file")
rig_init :: proc(r: ^Rig, ops: Ops) {
	r.ops = ops
	for &pair in r.ends {
		pair = {-1, -1}
	}
}

@(private = "file")
rig_close :: proc(r: ^Rig, fd: ^posix.FD) {
	if fd^ >= 0 {
		r.ops.close(r.ops.ctx, fd^)
		fd^ = -1
	}
}

@(private = "file")
rig_destroy :: proc(r: ^Rig) {
	for &pair in r.ends {
		rig_close(r, &pair[0])
		rig_close(r, &pair[1])
	}
}

// Moves a descriptor to the caller, who closes it from then on.
@(private = "file")
take :: proc(fd: ^posix.FD) -> posix.FD {
	v := fd^
	fd^ = -1
	return v
}

// The first count pipes. What was acquired before a refusal stays in the rig.
@(private = "file")
rig_open :: proc(r: ^Rig, count: int) -> bool {
	for &pair in r.ends[:count] {
		ends: [2]posix.FD
		if !r.ops.pipe(r.ops.ctx, &ends) {
			return false
		}
		pair = ends
	}
	return true
}

// Five pipes; the worker's ends of reply and slug are closed, so both streams have ended.
@(private = "file")
start_setup :: proc(r: ^Rig) -> bool {
	if !rig_open(r, OUTPUT) {
		return false
	}
	rig_close(r, &r.ends[REPLY][1])
	rig_close(r, &r.ends[SLUG][1])
	return true
}

// Six pipes, the reply frame and a child that has already left. No child exists on failure.
@(private = "file")
result_setup :: proc(r: ^Rig, frame: []u8) -> (pid: posix.pid_t, ok: bool) {
	if !rig_open(r, len(r.ends)) || !r.ops.write(r.ops.ctx, r.ends[REPLY][1], frame) {
		return 0, false
	}
	rig_close(r, &r.ends[REPLY][1])
	rig_close(r, &r.ends[SLUG][1])
	pid = r.ops.fork(r.ops.ctx)
	if pid <= 0 {
		return 0, false
	}
	return pid, true
}

// Moves the host's four ends into a Child, which exchange closes.
@(private = "file")
taken_child :: proc(r: ^Rig) -> Child {
	return {
		in_fd = take(&r.ends[REQUEST][1]),
		out_fd = take(&r.ends[REPLY][0]),
		err_fd = take(&r.ends[SLUG][0]),
		chan_fd = take(&r.ends[CHAN][1]),
	}
}

// Descriptor numbers that are never real, each open or closed.
@(private = "file")
Ledger :: struct {
	open:                                [12]bool,
	made, pipes, closes, forks, unowned: int,
	refuse_pipe:                         int, // this acquisition fails, 0 for none
	refuse_write, refuse_fork:           bool,
}

@(private = "file")
LEDGER_BASE :: 1000

@(private = "file")
ledger_ops :: proc(l: ^Ledger) -> Ops {
	// lifetime: l is the caller's and outlives the rig that holds these calls.
	return {
		ctx = l,
		pipe = proc(ctx: rawptr, ends: ^[2]posix.FD) -> bool {
			l := (^Ledger)(ctx)
			l.pipes += 1
			if l.pipes == l.refuse_pipe {
				return false
			}
			for &end in ends {
				l.open[l.made] = true
				end = posix.FD(LEDGER_BASE + l.made)
				l.made += 1
			}
			return true
		},
		write = proc(ctx: rawptr, _: posix.FD, _: []u8) -> bool {return !(^Ledger)(ctx).refuse_write},
		fork = proc(ctx: rawptr) -> posix.pid_t {
			l := (^Ledger)(ctx)
			l.forks += 1
			return l.refuse_fork ? -1 : 1
		},
		close = proc(ctx: rawptr, fd: posix.FD) {
			l := (^Ledger)(ctx)
			i := int(fd) - LEDGER_BASE
			if i < 0 || i >= l.made || !l.open[i] {
				l.unowned += 1
				return
			}
			l.open[i] = false
			l.closes += 1
		},
	}
}

// Every refused step of both setups unwinds exactly what was acquired.
@(private = "file")
refused_setup_leaks_nothing :: proc(t: ^testing.T) {
	Row :: struct {
		refuse_pipe:               int,
		refuse_write, refuse_fork: bool,
		result:                    bool, // the six pipe setup
		ends:                      int,
	}
	rows := [?]Row {
		{refuse_pipe = 1, ends = 0}, {refuse_pipe = 2, ends = 2}, {refuse_pipe = 3, ends = 4},
		{refuse_pipe = 4, ends = 6}, {refuse_pipe = 5, ends = 8},
		{refuse_pipe = 1, result = true, ends = 0}, {refuse_pipe = 2, result = true, ends = 2},
		{refuse_pipe = 3, result = true, ends = 4}, {refuse_pipe = 4, result = true, ends = 6},
		{refuse_pipe = 5, result = true, ends = 8}, {refuse_pipe = 6, result = true, ends = 10},
		{refuse_write = true, result = true, ends = 12}, {refuse_fork = true, result = true, ends = 12},
	}
	for row, i in rows {
		ledger := Ledger{refuse_pipe = row.refuse_pipe, refuse_write = row.refuse_write, refuse_fork = row.refuse_fork}
		rig: Rig
		rig_init(&rig, ledger_ops(&ledger))
		ok: bool
		if row.result {
			_, ok = result_setup(&rig, nil)
		} else {
			ok = start_setup(&rig)
		}
		rig_destroy(&rig)
		rig_destroy(&rig) // a second pass closes nothing
		testing.expectf(t, !ok, "row %d was accepted", i)
		testing.expectf(t, ledger.made == row.ends && ledger.closes == row.ends && ledger.unowned == 0,
			"row %d: %d made, %d closed, %d unowned", i, ledger.made, ledger.closes, ledger.unowned)
		testing.expectf(t, ledger.forks == (row.refuse_fork ? 1 : 0), "row %d: %d forks", i, ledger.forks)
	}
}

// Everything left in a pipe whose writers are closed.
@(private = "file")
drained :: proc(fd: posix.FD, into: []u8) -> string {
	n := 0
	for n < len(into) {
		got := posix.read(fd, raw_data(into[n:]), c.size_t(len(into)) - c.size_t(n))
		if got <= 0 {
			break
		}
		n += int(got)
	}
	return string(into[:n])
}

@(private = "file")
no_start_without_confirmed_silence :: proc(t: ^testing.T) {
	for row in ([]Probed {
		{"quiet", QUIET, QUIET, true},
		{"failed poll", BROKEN, QUIET, false},
		{"interrupted read, then end of stream", READY, INTERRUPTED_THEN_EOF, false},
	}) {
		rig: Rig
		rig_init(&rig, system_ops())
		defer rig_destroy(&rig)
		if !testing.expect(t, start_setup(&rig), "setup") {
			return
		}
		script := Script{polls = row.polls, reads = row.reads}
		ch := taken_child(&rig)
		grant_frame := [1]u8{'g'}
		start := [1]u8{'s'}
		rf := storage.Request_Frame{req = storage.Request{verb = .Put}}
		f := exchange(&ch, grant_frame[:], nil, start[:], storage.Grant_Frame{}, rf,
			deadline_after(time.Minute), Channel{fd = rig.ends[CALLER][0], poll = script_poll, read = script_read, ctx = &script},
			Streams{-1, -1, -1})
		// exchange closed the child's descriptors.
		sent: [8]u8
		if row.quiet {
			testing.expect_value(t, drained(rig.ends[CHAN][0], sent[:]), "gs")
			testing.expect_value(t, f.status, storage.Status.Unknown_Mutation)
		} else {
			testing.expect_value(t, drained(rig.ends[CHAN][0], sent[:]), "g")
			testing.expect_value(t, f, Failure{.Cancelled, .Ok})
		}
	}
}

// Quiet until the child is reaped, which is after the last probe of the loop.
@(private = "file")
Late :: struct {
	child:  ^Child,
	lose:   bool,
	script: Script,
}

@(private = "file")
late_poll :: proc(ctx: rawptr, fd: posix.FD) -> (int, posix.Errno) {
	l := (^Late)(ctx) // lifetime: the Late of the test
	if !l.lose || l.child.live {
		return 0, .NONE
	}
	return script_poll(&l.script, fd)
}

@(private = "file")
late_read :: proc(ctx: rawptr, fd: posix.FD) -> (int, posix.Errno) {
	l := (^Late)(ctx) // lifetime: the Late of the test
	return script_read(&l.script, fd)
}

@(private = "file")
no_result_without_confirmed_silence :: proc(t: ^testing.T) {
	frame := storage.encode_reply(storage.Reply{attempt = 1, generation = 3, verb = .Delete, target = "a/x", status = .Ok})
	if !testing.expect(t, frame != nil) {
		return
	}
	defer delete(frame)
	for row in ([]Probed {
		{"quiet", QUIET, QUIET, true},
		{"failed poll", BROKEN, QUIET, false},
		{"interrupted read, then end of stream", READY, INTERRUPTED_THEN_EOF, false},
	}) {
		rig: Rig
		rig_init(&rig, system_ops())
		defer rig_destroy(&rig)
		pid, ready := result_setup(&rig, frame)
		if !testing.expect(t, ready, "setup") {
			return
		}
		ch := taken_child(&rig)
		ch.pid, ch.live = pid, true
		late := Late{child = &ch, lose = !row.quiet, script = Script{polls = row.polls, reads = row.reads}}
		grant_frame := [1]u8{'g'}
		start := [1]u8{'s'}
		rf := storage.Request_Frame{attempt = 1, req = storage.Request{verb = .Delete, name = "a/x", generation = 3}}
		f := exchange(&ch, grant_frame[:], nil, start[:], storage.Grant_Frame{}, rf,
			deadline_after(time.Minute), Channel{fd = rig.ends[CALLER][0], poll = late_poll, read = late_read, ctx = &late},
			Streams{-1, i32(rig.ends[OUTPUT][1]), -1})
		rig_close(&rig, &rig.ends[OUTPUT][1])
		shown: [512]u8
		if row.quiet {
			testing.expect_value(t, f, Failure{})
			testing.expect(t, len(drained(rig.ends[OUTPUT][0], shown[:])) > 0, "the control shows no result")
		} else {
			testing.expect_value(t, f, Failure{.Unknown_Mutation, .Cancelled})
			testing.expect_value(t, drained(rig.ends[OUTPUT][0], shown[:]), "")
		}
	}
}

// The body array is handed over with its capacity, so its release has the size that
// was allocated, and the byte over the ceiling is still refused.
@(private = "file")
the_put_body_is_owned_whole :: proc(t: ^testing.T) {
	for row in ([]struct {
		body:    string,
		ceiling: int,
		limit:   int, // allocations granted
		want:    storage.Status,
	}{
		{"abc", 3, max(int), .Ok},
		{"", 3, max(int), .Ok},
		{"abc", 2, max(int), .Limit},
		{"abc", 3, 0, .Unavailable},
	}) {
		input, caller: [2]posix.FD
		if !testing.expect(t, posix.pipe(&input) == .OK, "pipe") {
			return
		}
		defer posix.close(input[0])
		if !testing.expect(t, posix.pipe(&caller) == .OK, "pipe") {
			posix.close(input[1])
			return
		}
		defer posix.close(caller[0])
		defer posix.close(caller[1])
		text := row.body
		if len(text) > 0 {
			testing.expect(t, posix.write(input[1], raw_data(text), c.size_t(len(text))) == len(text), "write")
		}
		posix.close(input[1])
		s := sized_over(row.limit)
		outer := context.allocator
		context.allocator = sized_allocator(&s)
		body, st := read_body(input[0], Channel{fd = caller[0]}, row.ceiling, deadline_after(time.Minute))
		context.allocator = outer
		testing.expectf(t, st == row.want, "%q under %d: %v", row.body, row.ceiling, st)
		testing.expect_value(t, string(body[:]), row.want == .Ok ? row.body : "")
		delete(body)
		testing.expectf(t, s.live == 0 && s.wrong == 0, "%q: %d live, %d wrong", row.body, s.live, s.wrong)
	}
}

// A list reply the host could not hold is its own failure. Only a malformed one is
// the worker's.
@(private = "file")
a_refused_allocation_is_not_a_bad_reply :: proc(t: ^testing.T) {
	rows := [?]storage.Entry{{key = "a/b", size = 1, etag = "e1"}, {key = "a/c", size = 22, etag = "e2"}}
	frame := storage.encode_reply(storage.Reply{attempt = 1, generation = 3, verb = .List, target = "a/", status = .Ok, entries = rows[:]})
	if !testing.expect(t, frame != nil) {
		return
	}
	defer delete(frame)
	// The last byte gone, with a header that agrees.
	cut := make([]u8, len(frame) - 1)
	defer delete(cut)
	copy(cut, frame)
	cut[3] = u8(len(cut) - storage.FRAME_HEADER)
	want := storage.Expect{attempt = 1, generation = 3, verb = .List, target = "a/"}
	entries := 2 * size_of(storage.Entry)

	refusing := sized_over(max(int))
	refusing.refuse_size, refusing.refuse_align = entries, align_of(storage.Entry)
	rep, err := storage.decode_reply(frame, want, sized_allocator(&refusing))
	testing.expect_value(t, err, storage.Wire_Error.No_Memory)
	testing.expect_value(t, len(rep.entries), 0)
	testing.expect(t, refusing.refused == 1 && refusing.live == 0, "the entries were not the refused request")
	_, cerr := storage.decode_reply(cut, want)
	testing.expect_value(t, cerr, storage.Wire_Error.Truncated)

	for row in ([]struct {
		name:   string,
		frame:  []u8,
		refuse: bool,
		want:   Failure,
	}{
		{"whole", frame, false, {}},
		{"refused entries", frame, true, {.Unavailable, .Ok}},
		{"cut", cut, false, {.Protocol, .Ok}},
	}) {
		rig: Rig
		rig_init(&rig, system_ops())
		defer rig_destroy(&rig)
		pid, ready := result_setup(&rig, row.frame)
		if !testing.expect(t, ready, "setup") {
			return
		}
		ch := taken_child(&rig)
		ch.pid, ch.live = pid, true
		script := Script{polls = QUIET, reads = QUIET}
		grant_frame := [1]u8{'g'}
		start := [1]u8{'s'}
		rf := storage.Request_Frame{attempt = 1, req = ct_list_request("a/", 10)}
		s := sized_over(max(int))
		if row.refuse {
			s.refuse_size, s.refuse_align = entries, align_of(storage.Entry)
		}
		outer := context.allocator
		context.allocator = sized_allocator(&s)
		f := exchange(&ch, grant_frame[:], nil, start[:], ct_grant(), rf,
			deadline_after(time.Minute), Channel{fd = rig.ends[CALLER][0], poll = script_poll, read = script_read, ctx = &script},
			Streams{-1, i32(rig.ends[OUTPUT][1]), -1})
		context.allocator = outer
		rig_close(&rig, &rig.ends[OUTPUT][1])
		shown: [512]u8
		text := drained(rig.ends[OUTPUT][0], shown[:])
		testing.expectf(t, f == row.want, "%s: %v", row.name, f)
		testing.expectf(t, (len(text) > 0) == (row.want == Failure{}), "%s: output %q", row.name, text)
		testing.expectf(t, s.live == 0 && s.wrong == 0 && s.refused == (row.refuse ? 1 : 0), "%s: %d live, %d refused", row.name, s.live, s.refused)
	}
}
