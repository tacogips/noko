#+build darwin
#+test
// The bounded write of the finished line: every call that takes the descriptor
// over or gives it back refused in turn, lost and stalled readers, and the
// pipes that stall them. Called from setup_refusals, so that the package keeps
// its registrations. Only descriptors that a case opens itself are written.
package connector_apple

import "core:c"
import "core:os"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private)
stream_cases :: proc(t: ^testing.T) {
	sink_loss(t)
	null_sink(t)
	short_writes(t)
	descriptor_restores(t)
	saturation_refusals(t)
}

// A pipe whose descriptors this test owns. -1 is an end already closed.
@(private = "file")
Sink :: struct {
	ends: [2]posix.FD,
}

@(private = "file")
sink_open :: proc(t: ^testing.T) -> (s: Sink, ok: bool) {
	ok = posix.pipe(&s.ends) == .OK
	testing.expect(t, ok, "no pipe")
	if !ok {s.ends = {-1, -1}}
	return
}

// One close per end: the end is forgotten first.
@(private = "file")
sink_close :: proc(t: ^testing.T, s: ^Sink, end: int) {
	fd := s.ends[end]
	if fd < 0 {return}
	s.ends[end] = -1
	testing.expect(t, posix.close(fd) == .OK, "an end was not closed")
}

@(private = "file")
NONBLOCK :: c.int(posix.O_NONBLOCK)

// Leaves no room in the pipe behind fd, and the flags of fd as they were. False
// when either is not certain. Nothing is written unless nonblocking mode is set,
// since a write to a full blocking pipe without a reader never returns.
@(private = "file")
saturate :: proc(fd: posix.FD, ops := Stream_Ops{}) -> bool {
	flags, read := stream_control(ops, fd, .GETFL)
	if !read {return false}
	if _, set := stream_control(ops, fd, .SETFL, flags | NONBLOCK); !set {return false}
	full := fill(fd, ops)
	_, restored := stream_control(ops, fd, .SETFL, flags)
	return full && restored
}

// Writes until a write of one byte would block. Every loop is bounded: a pipe
// takes far fewer writes than this.
@(private = "file")
fill :: proc(fd: posix.FD, ops: Stream_Ops) -> bool {
	filler: [4096]u8
	interrupted := 0
	for size in ([]int{len(filler), 512, 1}) {
		full := false
		for _ in 0 ..< 4096 {
			n, err := stream_write(ops, fd, filler[:size])
			switch {
			case n > 0:
			case n < 0 && err == .EAGAIN: full = true
			case n < 0 && err == .EINTR:
				interrupted += 1
				if interrupted > CALL_TRIES {return false}
			case: return false
			}
			if full {break}
		}
		if !full {return false}
	}
	return true
}

// What the pipe holds, up to the size of into.
@(private = "file")
drained :: proc(s: Sink, into: []u8) -> string {
	fds := [1]posix.pollfd{{fd = s.ends[0], events = {.IN}}}
	if posix.poll(raw_data(fds[:]), 1, 0) <= 0 {return ""}
	n := posix.read(s.ends[0], raw_data(into), len(into))
	return string(into[:max(int(n), 0)])
}

// XNU marks a descriptor that carried bytes in the flags GETFL answers, and
// SETFL cannot clear the mark. Every other bit is compared.
@(private = "file")
FD_WAS_WRITTEN :: c.int(0x10000)

// The flags of a borrowed write end: status flags and the signal of a closed pipe.
@(private = "file")
borrowed :: proc(fd: posix.FD) -> [2]c.int {
	return {posix.fcntl(fd, .GETFL) &~ FD_WAS_WRITTEN, posix.fcntl(fd, F_GETNOSIGPIPE)}
}

// The calls of one write or fill, by what they are for.
@(private = "file")
Call :: enum {
	Block,
	Get_Quiet,
	Get_Flags,
	Set_Quiet,
	Set_Flags,
	Confirm,
	Restore_Flags,
	Restore_Quiet,
	Restore_Mask,
}

@(private = "file")
ALWAYS :: max(int)

// Forwards to the real calls, except for the refused ones. Writes are answered
// here: accepts of them whole, every later one with after_n and after.
@(private = "file")
Calls :: struct {
	fail:       [Call]int, // the first this many of a call are refused
	error:      posix.Errno, // what a refused call reports
	ignore_set: bool, // Set_Flags reports success and changes nothing
	made:       [Call]int,
	restores:   [8]Call, // the first restoring calls, in order
	restored:   int,
	accepts:    int,
	after_n:    int,
	after:      posix.Errno,
	writes:     int,
	bytes:      int,
}

@(private = "file")
refuses :: proc(s: ^Calls, call: Call) -> bool {
	s.made[call] += 1
	if call >= .Restore_Flags && s.restored < len(s.restores) {
		s.restores[s.restored] = call
		s.restored += 1
	}
	return s.made[call] <= s.fail[call]
}

@(private = "file")
calls_ops :: proc(s: ^Calls) -> Stream_Ops {
	return {
		ctx = s, // lifetime: the case's, for one write or fill
		write = proc(ctx: rawptr, _: posix.FD, data: []u8) -> (int, posix.Errno) {
			s := (^Calls)(ctx)
			s.writes += 1
			if s.writes > s.accepts {return s.after_n, s.after}
			s.bytes += len(data)
			return len(data), .NONE
		},
		ctl = proc(ctx: rawptr, fd: posix.FD, cmd: posix.FCNTL_Cmd, arg: c.int) -> (c.int, posix.Errno) {
			s := (^Calls)(ctx)
			call: Call
			#partial switch cmd {
			case F_GETNOSIGPIPE: call = .Get_Quiet
			case .GETFL: call = s.made[.Set_Flags] == 0 ? .Get_Flags : .Confirm
			case F_SETNOSIGPIPE: call = arg == 1 ? .Set_Quiet : .Restore_Quiet
			case .SETFL: call = arg & NONBLOCK != 0 ? .Set_Flags : .Restore_Flags
			}
			if refuses(s, call) {return -1, s.error}
			if call == .Set_Flags && s.ignore_set {return 0, .NONE}
			value := posix.fcntl(fd, cmd, arg)
			return value, value == -1 ? posix.errno() : .NONE
		},
		mask = proc(ctx: rawptr, how: posix.Sig, set, old: ^posix.sigset_t) -> posix.Errno {
			s := (^Calls)(ctx)
			if refuses(s, how == .BLOCK ? .Block : .Restore_Mask) {return s.error}
			return posix.pthread_sigmask(how, set, old)
		},
	}
}

// What is written to: a pipe, the two devices and a regular file.
@(private = "file")
Target :: enum {
	Pipe,
	Null,
	Zero,
	File,
}

@(private = "file")
descriptor_restores :: proc(t: ^testing.T) {
	Row :: struct {
		name:       string,
		target:     Target,
		fail:       [Call]int,
		error:      posix.Errno,
		ignore_set: bool,
		ok:         bool,
		writes:     int,
		restores:   [3]int, // calls made for flags, no-SIGPIPE and mask
	}
	TEXT :: "0123456789"
	for row in ([]Row {
		{name = "intact", ok = true, writes = 1, restores = {1, 1, 1}},
		{name = "no block", fail = #partial [Call]int{.Block = ALWAYS}},
		{name = "no quiet", fail = #partial [Call]int{.Get_Quiet = ALWAYS}, restores = {0, 0, 1}},
		{name = "no flags", fail = #partial [Call]int{.Get_Flags = ALWAYS}, restores = {0, 0, 1}},
		{name = "quiet refused", fail = #partial [Call]int{.Set_Quiet = ALWAYS}, restores = {0, 0, 1}},
		{name = "pipe stays blocking", fail = #partial [Call]int{.Set_Flags = ALWAYS}, restores = {0, 1, 1}},
		{name = "device stays blocking", target = .Zero, fail = #partial [Call]int{.Set_Flags = ALWAYS}, restores = {0, 1, 1}},
		{name = "null stays blocking", target = .Null, fail = #partial [Call]int{.Set_Flags = ALWAYS}, ok = true, writes = 1, restores = {0, 1, 1}},
		{name = "file stays blocking", target = .File, fail = #partial [Call]int{.Set_Flags = ALWAYS}, ok = true, writes = 1, restores = {0, 1, 1}},
		{name = "setting keeps being interrupted", fail = #partial [Call]int{.Set_Flags = ALWAYS}, error = .EINTR, restores = {0, 1, 1}},
		{name = "flag silently dropped", ignore_set = true, restores = {1, 1, 1}},
		{name = "not confirmed", fail = #partial [Call]int{.Confirm = ALWAYS}, restores = {1, 1, 1}},
		{name = "flags interrupted", fail = #partial [Call]int{.Restore_Flags = 2}, error = .EINTR, ok = true, writes = 1, restores = {3, 1, 1}},
		{name = "quiet interrupted", fail = #partial [Call]int{.Restore_Quiet = 2}, error = .EINTR, ok = true, writes = 1, restores = {1, 3, 1}},
		{name = "mask interrupted", fail = #partial [Call]int{.Restore_Mask = 2}, error = .EINTR, ok = true, writes = 1, restores = {1, 1, 3}},
		{name = "flags kept", fail = #partial [Call]int{.Restore_Flags = ALWAYS}, writes = 1, restores = {1, 1, 1}},
		{name = "quiet kept", fail = #partial [Call]int{.Restore_Quiet = ALWAYS}, writes = 1, restores = {1, 1, 1}},
		{name = "mask kept", fail = #partial [Call]int{.Restore_Mask = ALWAYS}, writes = 1, restores = {1, 1, 1}},
		{name = "all kept", fail = #partial [Call]int{.Restore_Flags = ALWAYS, .Restore_Quiet = ALWAYS, .Restore_Mask = ALWAYS}, writes = 1, restores = {1, 1, 1}},
		{
			name = "all stay interrupted",
			fail = #partial [Call]int{.Restore_Flags = ALWAYS, .Restore_Quiet = ALWAYS, .Restore_Mask = ALWAYS},
			error = .EINTR,
			writes = 1,
			restores = {CALL_TRIES, CALL_TRIES, CALL_TRIES},
		},
	}) {
		pipe: Sink
		fd := posix.FD(-1)
		file: ^os.File
		switch row.target {
		case .Pipe:
			opened: bool
			if pipe, opened = sink_open(t); !opened {return}
			fd = pipe.ends[1]
		case .Null: fd = posix.open("/dev/null", {.WRONLY, .CLOEXEC})
		case .Zero: fd = posix.open("/dev/zero", {.WRONLY, .CLOEXEC})
		case .File:
			created: os.Error
			file, created = os.create_temp_file("", "noko-apple-stream-*")
			testing.expect(t, created == nil, "no temporary file")
			if created != nil {return}
			fd = posix.FD(os.fd(file))
		}
		defer {
			switch row.target {
			case .Pipe:
				sink_close(t, &pipe, 0)
				sink_close(t, &pipe, 1)
			case .Null, .Zero: if fd >= 0 {testing.expect(t, posix.close(fd) == .OK)}
			case .File:
				testing.expect(t, os.remove(os.name(file)) == nil)
				testing.expect(t, os.close(file) == nil)
			}
		}
		testing.expectf(t, fd >= 0, "%s: nothing to write to", row.name)
		if fd < 0 {continue}
		before := borrowed(fd)
		// A refused restoration of the mask leaves the stops of this thread held.
		mask: posix.sigset_t
		testing.expect(t, posix.pthread_sigmask(.BLOCK, nil, &mask) == .NONE)
		s := Calls{fail = row.fail, error = row.error == .NONE ? .EPERM : row.error, ignore_set = row.ignore_set, accepts = ALWAYS}
		data := TEXT
		done := write_stream(int(fd), transmute([]u8)data, time.Hour, calls_ops(&s))
		after := borrowed(fd)
		testing.expect(t, posix.pthread_sigmask(.SETMASK, &mask, nil) == .NONE)

		testing.expectf(t, done == row.ok, "%s: %v", row.name, done)
		testing.expectf(t, s.writes == row.writes && s.bytes == row.writes * len(TEXT), "%s: %d writes, %d bytes", row.name, s.writes, s.bytes)
		made := [3]int{s.made[.Restore_Flags], s.made[.Restore_Quiet], s.made[.Restore_Mask]}
		testing.expectf(t, made == row.restores, "%s: restoring calls %v", row.name, made)
		// Flags before no-SIGPIPE before the mask.
		for i in 1 ..< s.restored {testing.expectf(t, s.restores[i - 1] <= s.restores[i], "%s: order %v", row.name, s.restores)}
		// What could not be given back is the only thing that stays changed.
		want := before
		if row.fail[.Restore_Flags] == ALWAYS {want[0] |= NONBLOCK}
		if row.fail[.Restore_Quiet] == ALWAYS {want[1] = 1}
		testing.expectf(t, after == want, "%s: left %v, not %v", row.name, after, want)
	}
}

// The fixture's own fill: nothing is written before nonblocking mode is set, and
// only a write that would block ends it.
@(private = "file")
saturation_refusals :: proc(t: ^testing.T) {
	Row :: struct {
		name:          string,
		fail:          [Call]int,
		accepts:       int,
		after_n:       int,
		after:         posix.Errno,
		writes:        int,
	}
	for row in ([]Row {
		{name = "flags unread", fail = #partial [Call]int{.Get_Flags = ALWAYS}},
		{name = "flags not set", fail = #partial [Call]int{.Set_Flags = ALWAYS}},
		{name = "another error", accepts = 2, after_n = -1, after = .EPIPE, writes = 3},
		{name = "no progress", accepts = 2, writes = 3},
		{name = "never full", accepts = ALWAYS, writes = 4096},
		{name = "only interrupted", after_n = -1, after = .EINTR, writes = CALL_TRIES + 1},
		{name = "not restored", fail = #partial [Call]int{.Restore_Flags = ALWAYS}, after_n = -1, after = .EAGAIN, writes = 3},
	}) {
		pipe, opened := sink_open(t)
		if !opened {return}
		defer {
			sink_close(t, &pipe, 0)
			sink_close(t, &pipe, 1)
		}
		s := Calls{fail = row.fail, error = .EPERM, accepts = row.accepts, after_n = row.after_n, after = row.after}
		testing.expectf(t, !saturate(pipe.ends[1], calls_ops(&s)), "%s: accepted", row.name)
		testing.expectf(t, s.writes == row.writes, "%s: %d writes", row.name, s.writes)
		// Flags that were changed are asked back on every path.
		changed := row.fail[.Get_Flags] == 0 && row.fail[.Set_Flags] == 0
		testing.expectf(t, s.made[.Restore_Flags] == (changed ? 1 : 0), "%s: %d restorations", row.name, s.made[.Restore_Flags])
	}

	pipe, opened := sink_open(t)
	if !opened {return}
	defer {
		sink_close(t, &pipe, 0)
		sink_close(t, &pipe, 1)
	}
	before := borrowed(pipe.ends[1])
	testing.expect(t, saturate(pipe.ends[1]), "a real pipe was not filled")
	testing.expect_value(t, borrowed(pipe.ends[1]), before)
}

// A change whose line cannot leave was still made once, and is not made again.
@(private = "file")
sink_loss :: proc(t: ^testing.T) {
	Row :: struct {
		name:                   string,
		closed, full, err_full: bool,
		kept:                   bool, // standard output's flags cannot be given back
		code:                   int,
		line, advice:           string,
	}
	LINE :: `{"ok":false,"code":"TIMEOUT","message":"` + MAYBE_AFTER_DIALOG + `","write_outcome":"unknown"}` + "\n"
	ADVICE :: "noko apple: output failed\n"
	for row in ([]Row {
		{name = "drained", code = 6, line = LINE},
		{name = "reader gone", closed = true, code = OUTPUT_FAILED, advice = ADVICE},
		{name = "reader stalled", full = true, code = OUTPUT_FAILED, advice = ADVICE},
		{name = "both lost", closed = true, err_full = true, code = OUTPUT_FAILED},
		{name = "both stalled", full = true, err_full = true, code = OUTPUT_FAILED},
		{name = "not given back", kept = true, code = OUTPUT_FAILED, line = LINE, advice = ADVICE},
	}) {
		out, out_ok := sink_open(t)
		errs, errs_ok := sink_open(t)
		defer {
			for end in 0 ..< 2 {
				sink_close(t, &out, end)
				sink_close(t, &errs, end)
			}
		}
		if !out_ok || !errs_ok {return}
		// A row whose pipe is not known to be full is left before anything runs.
		if (row.full && !saturate(out.ends[1])) || (row.err_full && !saturate(errs.ends[1])) {
			testing.expectf(t, false, "%s: not saturated", row.name)
			continue
		}
		if row.closed {sink_close(t, &out, 0)}
		flags := [2][2]c.int{borrowed(out.ends[1]), borrowed(errs.ends[1])}
		calls := Calls{fail = #partial [Call]int{.Restore_Flags = ALWAYS}, error = .EPERM}
		ops: Stream_Ops
		if row.kept {
			ops = calls_ops(&calls)
			ops.write = nil // the line really leaves
			flags[0][0] |= NONBLOCK
		}
		f := Fake{status = .Timeout}
		system := fake_system(&f)
		started := time.tick_now()
		code := process_into(&system, {"notes", "delete", "--id", "n"}, int(out.ends[1]), int(errs.ends[1]), 50 * time.Millisecond, ops)
		testing.expectf(t, time.tick_since(started) < 30 * time.Second, "%s: the write did not end", row.name)
		testing.expectf(t, code == row.code, "%s: exit %d", row.name, code)
		testing.expectf(t, f.calls == 1, "%s: %d changes", row.name, f.calls)
		testing.expect_value(t, borrowed(out.ends[1]), flags[0])
		testing.expect_value(t, borrowed(errs.ends[1]), flags[1])
		buffer: [1024]u8
		if !row.full && !row.closed {testing.expect_value(t, drained(out, buffer[:]), row.line)}
		if !row.err_full {testing.expect_value(t, drained(errs, buffer[:]), row.advice)}
	}
}

// A device that may refuse the nonblocking flag still takes the line.
@(private = "file")
null_sink :: proc(t: ^testing.T) {
	null := posix.open("/dev/null", {.WRONLY, .CLOEXEC})
	testing.expect(t, null >= 0, "no /dev/null")
	if null < 0 {return}
	defer testing.expect(t, posix.close(null) == .OK)
	f := Fake{status = .Timeout}
	system := fake_system(&f)
	testing.expect_value(t, process_into(&system, {"notes", "delete", "--id", "n"}, int(null), int(null), time.Second), 6)
	testing.expect_value(t, f.calls, 1)
}

// A scripted stream: each step is how many bytes it takes, or an error.
@(private = "file")
Scripted_Stream :: struct {
	steps:     []struct {
		take: int,
		err:  posix.Errno,
	},
	at, waits: int,
	taken:     [64]u8,
	length:    int,
}

@(private = "file")
scripted_ops :: proc(s: ^Scripted_Stream) -> Stream_Ops {
	return {
		ctx = s, // lifetime: the row's, for the one write
		write = proc(ctx: rawptr, _: posix.FD, data: []u8) -> (int, posix.Errno) {
			s := (^Scripted_Stream)(ctx)
			step := s.steps[min(s.at, len(s.steps) - 1)] // the last step repeats
			s.at += 1
			if step.err != .NONE {return -1, step.err}
			n := copy(s.taken[s.length:], data[:min(step.take, len(data))])
			s.length += n
			return n, .NONE
		},
		wait = proc(ctx: rawptr, _: posix.FD, _: int) {
			(^Scripted_Stream)(ctx).waits += 1
			time.sleep(time.Millisecond)
		},
	}
}

@(private = "file")
short_writes :: proc(t: ^testing.T) {
	Step :: type_of(Scripted_Stream{}.steps[0])
	TEXT :: "0123456789"
	Row :: struct {
		name:  string,
		steps: []Step,
		ok:    bool,
		taken: string,
		waits: int, // at least
	}
	for row in ([]Row {
		{"short progress", {{3, .NONE}}, true, TEXT, 0},
		{"interrupted", {{0, .EINTR}, {4, .NONE}, {0, .EINTR}, {6, .NONE}}, true, TEXT, 0},
		{"full then room", {{0, .EAGAIN}, {0, .EAGAIN}, {10, .NONE}}, true, TEXT, 2},
		{"stalled", {{2, .NONE}, {0, .EAGAIN}}, false, "01", 1},
		{"only interrupted", {{0, .EINTR}}, false, "", 0},
		{"broken", {{5, .NONE}, {0, .EPIPE}}, false, "01234", 0},
		{"no progress", {{0, .NONE}}, false, "", 0},
	}) {
		pipe, ok := sink_open(t)
		if !ok {return}
		defer {
			sink_close(t, &pipe, 0)
			sink_close(t, &pipe, 1)
		}
		s := Scripted_Stream{steps = row.steps}
		data := TEXT
		done := write_stream(int(pipe.ends[1]), transmute([]u8)data, 50 * time.Millisecond, scripted_ops(&s))
		testing.expectf(t, done == row.ok, "%s: %v", row.name, done)
		testing.expectf(t, string(s.taken[:s.length]) == row.taken, "%s: %q", row.name, string(s.taken[:s.length]))
		testing.expectf(t, s.waits >= row.waits, "%s: %d waits", row.name, s.waits)
	}
}
