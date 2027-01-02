#+build darwin
package main

import fp "../../flowplan"
import fr "../../flowrun"
import nr "../../noderun"
import "../../runhome"
import "../../runhost"
import "core:mem"
import "core:sys/posix"

@(private = "file")
NAMED_ENCODED_LIMIT :: 6 * fr.MAX_TEXT_BYTES + 2
@(private = "file")
NAMED_LINE_LIMIT :: 2 * NAMED_ENCODED_LIMIT + 256

// The Object seed borrows the admitted plan during this call. Keep only the verdict.
@(private)
named_reply_preflight :: proc(plan: ^fp.Plan, a: mem.Allocator) -> bool {
	seed, ready := runhost.named_preflight(plan)
	if !ready || seed == "" {return ready}
	encoded: [NAMED_ENCODED_LIMIT]u8
	defer mem.zero_explicit(raw_data(encoded[:]), len(encoded))
	n, failure := nr.encode_reply_value(.Object, transmute([]u8)seed, encoded[:], a)
	return failure == .None && n > 0 && n <= len(encoded)
}

@(private)
Named_Reply_Status :: enum u8 {Invalid, Completed, Failed, Cancelled, Timed_Out}

// The adapter calls this after confirmation and checked cleanup, with SIGPIPE
// ignored by the host. value is borrowed for the duration of this call.
@(private)
named_reply_write :: proc(id: u64, status: Named_Reply_Status, kind: runhost.Named_Value, value: []u8, a: mem.Allocator) -> bool {
	return named_reply_deliver(id, status, kind, value, a, named_reply_fd_write, nil)
}

// lifetime: value borrows the host's confirmed bytes through this call only.
@(private)
named_json_write :: proc(_: rawptr, id: u64, status: runhost.Named_Status, kind: runhost.Named_Value, value: []u8) -> bool {
	reply_status := Named_Reply_Status.Invalid
	switch status {
	case .Invalid:
	case .Completed: reply_status = .Completed
	case .Failed: reply_status = .Failed
	case .Cancelled: reply_status = .Cancelled
	case .Timed_Out: reply_status = .Timed_Out
	}
	return named_reply_write(id, reply_status, kind, value, context.allocator)
}

@(private)
Named_Reply_Transfer :: #type proc(ctx: rawptr, fd: posix.FD, data: []u8) -> (int, posix.Errno)

@(private = "file")
named_reply_fd_write :: proc(_: rawptr, fd: posix.FD, data: []u8) -> (int, posix.Errno) {
	n := posix.write(fd, raw_data(data), uint(len(data)))
	return int(n), posix.errno() if n < 0 else .NONE
}

// lifetime: transfer borrows ctx and each supplied slice only during the call.
@(private)
named_reply_deliver :: proc(id: u64, status: Named_Reply_Status, kind: runhost.Named_Value, value: []u8,
                            a: mem.Allocator, transfer: Named_Reply_Transfer, ctx: rawptr) -> bool {
	if transfer == nil {return false}
	line: [NAMED_LINE_LIMIT]u8
	defer mem.zero_explicit(raw_data(line[:]), len(line))
	n := named_reply_line(id, status, kind, value, line[:], a)
	if n == 0 {
		_ = named_reply_transfer(transfer, ctx, posix.FD(posix.STDERR_FILENO), transmute([]u8)string("noko: run: result unavailable\n"))
		return false
	}
	if !named_reply_transfer(transfer, ctx, posix.FD(posix.STDOUT_FILENO), line[:n]) {
		_ = named_reply_transfer(transfer, ctx, posix.FD(posix.STDERR_FILENO), transmute([]u8)string("noko: run: write_failed\n"))
		return false
	}
	return true
}

@(private = "file")
named_reply_line :: proc(id: u64, status: Named_Reply_Status, kind: runhost.Named_Value, value, line: []u8,
                         a: mem.Allocator) -> int {
	if id == 0 || len(value) > fr.MAX_TEXT_BYTES {return 0}
	status_text: string
	switch status {
	case .Invalid: return 0
	case .Completed: status_text = "completed"
	case .Failed: status_text = "failed"
	case .Cancelled: status_text = "cancelled"
	case .Timed_Out: status_text = "timed_out"
	}
	if status_text == "" {return 0}

	reply_kind: nr.Reply_Value
	switch kind {
	case .Invalid: return 0
	case .Absent: reply_kind = .Absent
	case .Text: reply_kind = .Text
	case .Object: reply_kind = .Object
	}
	has_value := reply_kind == .Text || reply_kind == .Object
	if reply_kind == .Invalid || (status == .Completed) != has_value {return 0}

	encoded: [NAMED_ENCODED_LIMIT]u8
	defer mem.zero_explicit(raw_data(encoded[:]), len(encoded))
	n, failure := nr.encode_reply_value(reply_kind, value, encoded[:], a)
	if failure != .None || n <= 0 || n > len(encoded) {return 0}

	encoded_text := string(encoded[:n])
	digits: [runhome.MAX_NAME]u8
	id_text := runhome.number_text(id, &digits)
	parts := []string{
		`{"output":`, encoded_text, `,"rootOutput":`, encoded_text,
		`,"session":{"sessionId":"`, id_text, `"},"sessionId":"`, id_text,
		`","status":"`, status_text, "\"}\n",
	}
	at := 0
	for part in parts {
		if len(part) > len(line) - at {return 0}
		copied := copy(line[at:], part)
		if copied != len(part) {return 0}
		at += copied
	}
	return at
}

@(private = "file")
named_reply_transfer :: proc(transfer: Named_Reply_Transfer, ctx: rawptr, fd: posix.FD, data: []u8) -> bool {
	at := 0
	for at < len(data) {
		n, err := transfer(ctx, fd, data[at:])
		if n == -1 && err == .EINTR {continue}
		if err != .NONE || n <= 0 || n > len(data) - at {return false}
		at += n
	}
	return true
}
