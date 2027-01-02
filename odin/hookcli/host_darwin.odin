#+build darwin
package hookcli

// Process edge: argv, named environment values, one bounded input and checked
// output. No other environment value is read or listed.

import agenthook "../agenthook"
import pdfcli "../pdfcli"
import "core:c"
import "core:mem"
import "core:sys/posix"
import "core:time"

// `tail` is argv after "hook". SIGPIPE is ignored so that a closed stdout is a
// write error and not a signal death.
process_main :: proc(tail: []string) -> int {
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	return run(tail, context.allocator)
}

@(private)
env_value :: proc(name: cstring) -> string {
	value := posix.getenv(name)
	if value == nil {
		return ""
	}
	return string(value)
}

@(private)
read_env :: proc() -> agenthook.Env {
	return agenthook.Env {
		recording         = env_value("NOKO_HOOK_RECORDING"),
		capture           = env_value("NOKO_HOOK_CAPTURE_RAW"),
		strict            = env_value("NOKO_HOOK_STRICT"),
		workflow          = env_value("NOKO_WORKFLOW_ID"),
		execution         = env_value("NOKO_WORKFLOW_EXECUTION_ID"),
		node              = env_value("NOKO_NODE_ID"),
		node_execution    = env_value("NOKO_NODE_EXEC_ID"),
		manager_step      = env_value("NOKO_MANAGER_STEP_ID"),
		manager_node_exec = env_value("NOKO_MANAGER_NODE_EXEC_ID"),
		manager_session   = env_value("NOKO_MANAGER_SESSION_ID"),
		backend           = env_value("NOKO_AGENT_BACKEND"),
	}
}

// Opens a named regular file. The leaf is not followed and a FIFO cannot block.
@(private)
open_input :: proc(path: string) -> i32 {
	buf: [1024]u8
	if len(path) == 0 || len(path) >= len(buf) {
		return -1
	}
	copy(buf[:], path)
	fd := hk_openat(AT_FDCWD, cstring(&buf[0]), O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_NOCTTY | O_CLOEXEC)
	if fd < 0 {
		return -1
	}
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK || !posix.S_ISREG(s.st_mode) {
		posix.close(posix.FD(fd))
		return -1
	}
	return fd
}

// Reads to end of input or until `buf` is full.
@(private)
read_input :: proc(args: Args, buf: []u8) -> (n: int, ok: bool) {
	fd: i32 = 0
	if args.source == .File {
		fd = open_input(args.file)
		if fd < 0 {
			return 0, false
		}
	}
	defer if args.source == .File {
		posix.close(posix.FD(fd))
	}
	for n < len(buf) {
		remaining := len(buf) - n
		got := int(posix.read(posix.FD(fd), raw_data(buf[n:]), c.size_t(uint(remaining))))
		if got > 0 {
			n += got
			continue
		}
		if got == 0 {
			break
		}
		err := hk_errno()^
		if err == EAGAIN {
			time.sleep(time.Millisecond)
		} else if err != EINTR {
			return n, false
		}
	}
	return n, true
}

@(private)
record :: proc(receipt: agenthook.Receipt, a: mem.Allocator) -> agenthook.Sink_Result {
	w: pdfcli.Writer
	if !pdfcli.writer_init(&w, agenthook.MAX_LINE_BYTES, a) {
		return .Refused
	}
	defer pdfcli.writer_destroy(&w)
	render_line(&w, receipt)
	if !pdfcli.writer_ok(&w) {
		return .Refused
	}
	// The root is read only when an append is due. There is no default.
	return append_capture(env_value("NOKO_HOOK_APP_ROOT"), w.buf[:])
}

@(private)
run :: proc(tail: []string, a: mem.Allocator) -> int {
	args, usage := parse_args(tail)
	if usage != .None {
		_ = pdfcli.write_all(.Err, usage_message(usage))
		return 2
	}
	backing: []u8
	defer delete(backing, a)
	data: []u8
	read_ok := true
	if args.source != .Dry_Run {
		buf, err := make([]u8, agenthook.MAX_INPUT_BYTES + 1, a)
		if err != nil {
			read_ok = false
		} else {
			backing = buf
			n: int
			n, read_ok = read_input(args, buf)
			data = buf[:n]
		}
	}
	decision := agenthook.decide(args.vendor, args.source, read_ok, data, read_env())
	sink := agenthook.Sink_Result.Refused
	if decision.kind == .Append {
		sink = record(decision.receipt, a)
	}
	outcome := agenthook.settle(decision, sink)
	if outcome.status == .Failed {
		_ = pdfcli.write_all(.Err, error_message(outcome.error))
		return 1
	}
	w: pdfcli.Writer
	if !pdfcli.writer_init(&w, MAX_RESULT_BYTES, a) {
		return 1
	}
	defer pdfcli.writer_destroy(&w)
	render_result(&w, args, outcome)
	// A failed write never repeats the capture.
	if !pdfcli.writer_ok(&w) || !pdfcli.write_all(.Out, string(w.buf[:])) {
		return 1
	}
	return 0
}
