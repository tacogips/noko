#+build darwin
package main

import delegate "../../delegate"
import dstore "../../delegate/store"
import pdfcli "../../pdfcli"
import specialistcli "../../specialistcli"
import "core:reflect"
import "core:strings"
import "core:sys/posix"

@(private)
Send_Write :: proc(ctx: rawptr, bytes: string) -> bool

// The launch frame owns this record. The sink borrows bytes and ctx only for
// the synchronous call on the command thread and must not retain either.
@(private)
Send_Output :: struct {
	write: Send_Write,
	ctx:   rawptr,
	lost:  bool,
}

@(private)
send_ignore_sigpipe :: proc() -> bool {
	action := posix.sigaction_t{sa_handler = cast(proc "c" (posix.Signal))posix.SIG_IGN}
	return posix.sigaction(.SIGPIPE, &action, nil) == .OK
}

@(private)
out_line :: proc(text: string) -> bool {
	return pdfcli.write_all(.Out, text)
}

@(private)
err_line :: proc(parts: ..string) {
	for p in parts {_ = pdfcli.write_all(.Err, p)}
	_ = pdfcli.write_all(.Err, "\n")
}

@(private)
send_stdout :: proc(_: rawptr, bytes: string) -> bool {
	return out_line(bytes)
}

@(private = "file")
send_writable :: proc(output: ^Send_Output) -> bool {
	return output != nil && !output.lost
}

@(private = "file")
send_frame :: proc(output: ^Send_Output, bytes: string) -> bool {
	if !send_writable(output) {return false}
	if output.write == nil || !output.write(output.ctx, bytes) {
		output.lost = true
		return false
	}
	return true
}

@(private)
send_output_status :: proc(output: ^Send_Output, id: string, code: int) -> int {
	if output == nil || !output.lost {return code}
	PREFIX :: "noko: send: incomplete JSONL output for drone "
	line: [len(PREFIX) + 36 + 1]u8
	copy(line[:], PREFIX)
	used := len(PREFIX) + copy(line[len(PREFIX):len(line)-1], id)
	line[used] = '\n'
	_ = pdfcli.write_all(.Err, string(line[:used+1]))
	return code != 0 ? code : 1
}

// Allow 128 bytes for the literal framing of each rendered JSONL buffer.
// That includes the two-line result or the owner-lost explanation in an
// error frame. Decimal i64 fields reserve another 20 bytes each.
@(private = "file")
SEND_FRAME_LITERALS :: 128
@(private = "file")
I64_DECIMAL_BYTES :: 20

// quoted_len adds at most six bytes per input byte plus the two quotes.
// Check that bound before calling it, then check the sum before allocating.
@(private = "file")
send_frame_builder :: proc(
	output: ^Send_Output,
	overhead: int,
	fields: ..string,
) -> (strings.Builder, bool) {
	capacity := overhead
	for field in fields {
		if len(field) > (max(int) - 2) / 6 {
			output.lost = true
			return {}, false
		}
		width := specialistcli.quoted_len(field)
		if width > max(int) - capacity {
			output.lost = true
			return {}, false
		}
		capacity += width
	}
	b, refused := strings.builder_make_len_cap(0, capacity, context.temp_allocator)
	if refused != nil {
		output.lost = true
		return {}, false
	}
	return b, true
}

@(private)
announce :: proc(r: dstore.Record, format: delegate.Format, output: ^Send_Output) {
	if format == .Jsonl {
		if !send_writable(output) {return}
		b, staged := send_frame_builder(output, SEND_FRAME_LITERALS, r.id, r.topic)
		if !staged {return}
		delegate.render_routing_frame(&b, r)
		_ = send_frame(output, strings.to_string(b))
		return
	}
	b := strings.builder_make(context.temp_allocator)
	delegate.render_drone_line(&b, r.id)
	_ = pdfcli.write_all(.Err, strings.to_string(b))
}

@(private)
print_progress :: proc(r: dstore.Record, format: delegate.Format, output: ^Send_Output = nil) {
	switch format {
	case .Text:
		b := strings.builder_make(context.temp_allocator)
		delegate.render_progress_text(&b, r.state)
		_ = pdfcli.write_all(.Err, strings.to_string(b))
	case .Jsonl:
		if !send_writable(output) {return}
		b, staged := send_frame_builder(output, SEND_FRAME_LITERALS + 2*I64_DECIMAL_BYTES, r.id, delegate.state_name(r.state))
		if !staged {return}
		delegate.render_progress_frame(&b, r)
		_ = send_frame(output, strings.to_string(b))
	case .Json:
	}
}

@(private)
interrupted :: proc(id: string, format: delegate.Format, output: ^Send_Output) -> int {
	if format == .Jsonl && send_writable(output) {
		frame, refused := strings.concatenate({
			`{"message":"interrupted; drone `, id, `","type":"error"}`, "\n",
		}, context.temp_allocator)
		if refused == nil {
			_ = send_frame(output, frame)
		} else {
			output.lost = true
		}
	}
	err_line("interrupted; drone ", id)
	return 1
}

@(private)
receipt :: proc(r: dstore.Record, format: delegate.Format, output: ^Send_Output) -> int {
	if format == .Jsonl {
		if !send_writable(output) {return 0}
		b, staged := send_frame_builder(output, SEND_FRAME_LITERALS, r.id, r.topic)
		if !staged {return 1}
		delegate.render_receipt(&b, r, format)
		return send_frame(output, strings.to_string(b)) ? 0 : 1
	}
	b := strings.builder_make(context.temp_allocator)
	delegate.render_receipt(&b, r, format)
	return out_line(strings.to_string(b)) ? 0 : 1
}

// Preview prints the historical text after the JSONL progress. Put even
// these writes through the launch sink. The live decision has already run.
@(private)
send_preview :: proc(call: ^Turn_Call, output: ^Send_Output) -> int {
	if output == nil {return turn_print(call)}
	if output.lost {return 0}
	b := call.result.binding
	status, known := reflect.enum_name_from_value(call.result.proposal.status)
	if !known {
		output.lost = true
		return 1
	}
	header, refused := strings.concatenate({"proposal ", b.id, " review ", b.review, " status ", status, "\n"}, context.temp_allocator)
	if refused != nil {
		output.lost = true
		return 1
	}
	if !send_frame(output, header) || !send_frame(output, b.preview) {return 1}
	if call.result.decision_id != "" {
		decision, err := strings.concatenate({"decision ", call.result.decision_id, "\n"}, context.temp_allocator)
		if err != nil {
			output.lost = true
			return 1
		}
		if !send_frame(output, decision) {return 1}
	}
	return 0
}

// Reserve stderr separately so a failed or muted stdout still reports the
// terminal state or truncation. The bound covers the owner-lost explanation,
// framing, LF and both decimal widths. Normally the diagnostic fits on stack.
@(private = "file")
send_result_stderr :: proc(r: dstore.Record, backing: []u8) -> (strings.Builder, bool) {
	overhead := SEND_FRAME_LITERALS + 2*I64_DECIMAL_BYTES
	if len(r.id) > max(int) - overhead || len(r.reason) > max(int) - overhead - len(r.id) {
		return {}, false
	}
	capacity := overhead + len(r.id) + len(r.reason)
	if capacity <= len(backing) {return strings.builder_from_bytes(backing), true}
	b, refused := strings.builder_make_len_cap(0, capacity, context.temp_allocator)
	return b, refused == nil
}

@(private = "file")
send_jsonl_result :: proc(output: ^Send_Output, r: dstore.Record, answer: string) -> bool {
	stderr_buffer: [256]u8
	err, stderr_ready := send_result_stderr(r, stderr_buffer[:])
	out: strings.Builder
	writable := send_writable(output)
	stdout_ready := false
	if writable {
		#partial switch r.state {
		case .Completed, .Truncated:
			out, stdout_ready = send_frame_builder(output, SEND_FRAME_LITERALS + I64_DECIMAL_BYTES, r.id, answer)
		case:
			if stderr_ready {
				out, stdout_ready = send_frame_builder(output, SEND_FRAME_LITERALS, r.id, delegate.state_name(r.state), r.reason)
			} else {
				output.lost = true
			}
		}
	}
	// A reservation failure returns a zero builder, which would allocate
	// from the caller's heap on the next write. Discard that stream with
	// a fixed empty builder, including when stdout was already muted. The failed
	// state renderer quotes the ended message from the reserved stderr builder.
	if !stdout_ready {out = strings.builder_from_bytes(nil)}
	if !stderr_ready {err = strings.builder_from_bytes(nil)}
	delegate.render_result(&out, &err, r, answer, .Jsonl)
	stdout_ok := !writable || (stdout_ready && send_frame(output, strings.to_string(out)))
	stderr_ok := stderr_ready && (strings.builder_len(err) == 0 || pdfcli.write_all(.Err, strings.to_string(err)))
	return stdout_ok && stderr_ok
}

// The stored answer and the result text, and the exit code.
@(private)
print_result :: proc(s: ^dstore.Store, r: dstore.Record, format: delegate.Format, output: ^Send_Output = nil) -> int {
	text: string
	if r.state == .Completed || r.state == .Truncated {
		got: dstore.Status
		text, got = dstore.answer(s, r.id)
		if got != .Ok {
			err_line("noko: drone ", r.id, ": the answer could not be read")
			return 1
		}
	}
	ok: bool
	if output != nil {
		ok = send_jsonl_result(output, r, text)
	} else {
		out := strings.builder_make(context.temp_allocator)
		err := strings.builder_make(context.temp_allocator)
		delegate.render_result(&out, &err, r, text, format)
		stdout_ok := strings.builder_len(out) == 0 || out_line(strings.to_string(out))
		stderr_ok := strings.builder_len(err) == 0 || pdfcli.write_all(.Err, strings.to_string(err))
		ok = stdout_ok && stderr_ok
	}
	if !ok {
		err_line("noko: error: writing the result failed")
		return 1
	}
	return delegate.exit_of(r.state)
}
