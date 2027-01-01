#+test
#+build darwin
package main

import fp "../../flowplan"
import fr "../../flowrun"
import ph "../../planhost"
import "../../runhost"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(test)
named_reply_preflight_checks_admitted_object_seed :: proc(t: ^testing.T) {
	pass_prefix :: `{"format":"noko-plan-1","id":"fixture","entryStepId":"a",
		"steps":[{"id":"b","nodeId":"pass"},{"id":"a","nodeId":"seed"}],
		"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}],
		"nodes":[{"id":"pass","kind":"pass"},{"id":"seed","kind":"literal","text":`
	literal_prefix :: `{"format":"noko-plan-1","id":"fixture","entryStepId":"a",
		"parameters":[{"name":"p","type":"text","default":"[]"}],
		"steps":[{"id":"a","nodeId":"seed"}],"transitions":[],
		"nodes":[{"id":"seed","kind":"literal","text":`
	cases := [?]struct{source: string, allowed: bool, object: bool}{
		{pass_prefix + `"{\"value\":42}"}]}`, true, true},
		{pass_prefix + `"[]"}]}`, false, true},
		{pass_prefix + `"42"}]}`, false, true},
		{pass_prefix + `"{"}]}`, false, true},
		{pass_prefix + `"{\"a\":1,\"\\u0061\":2}"}]}`, false, true},
		{literal_prefix + `"[]"}]}`, true, false},
		{literal_prefix + `{"param":"p"}}]}`, false, false},
	}
	for c in cases {
		plan, d := ph.open_inputs(transmute([]u8)c.source, {}, ph.local_caps(false), context.allocator)
		defer fp.release(&plan)
		if !testing.expect_value(t, d.code, fp.Code.None) {continue}
		seed, shape_ok := runhost.named_preflight(&plan)
		if c.object {testing.expect(t, shape_ok && seed != "")}
		testing.expect_value(t, named_reply_preflight(&plan, context.allocator), c.allowed)
		if c.object && c.allowed {
			testing.expect(t, !named_reply_preflight(&plan, mem.nil_allocator()))
		}
	}
	testing.expect(t, !named_reply_preflight(nil, context.allocator))
}

@(private = "file")
Named_Reply_Test_Write :: struct {
	out: [2 * (6 * fr.MAX_TEXT_BYTES + 2) + 256]u8,
	diagnostic: [64]u8,
	out_used, diagnostic_used, calls, diagnostic_calls: int,
	short_first: int,
	interrupt_second: bool,
	fail_at, fail_count: int,
	fail_errno: posix.Errno,
}

@(private = "file")
named_reply_test_transfer :: proc(ctx: rawptr, fd: posix.FD, data: []u8) -> (int, posix.Errno) {
	if ctx == nil {return -1, .EIO}
	sink := cast(^Named_Reply_Test_Write)ctx
	switch fd {
	case posix.FD(posix.STDERR_FILENO):
		sink.diagnostic_calls += 1
		sink.diagnostic_used = copy(sink.diagnostic[:], data)
		return sink.diagnostic_used, .NONE
	case posix.FD(posix.STDOUT_FILENO):
		sink.calls += 1
		if sink.calls == sink.fail_at {return sink.fail_count, sink.fail_errno}
		if sink.calls == 2 && sink.interrupt_second {return -1, .EINTR}
		chunk := data
		if sink.calls == 1 && sink.short_first > 0 {chunk = data[:min(len(data), sink.short_first)]}
		if len(chunk) > len(sink.out) - sink.out_used {return -1, .EIO}
		count := copy(sink.out[sink.out_used:], chunk)
		sink.out_used += count
		return count, .NONE
	}
	return -1, .EIO
}

@(private = "file")
NAMED_REPLY_OBJECT_FIXTURE :: `{"z":[false,null,{"y":-0,"a":1.50E+009}],"value":42}`
@(private = "file")
NAMED_REPLY_OBJECT_LINE :: `{"output":{"value":42,"z":[false,null,{"a":1.50E+009,"y":-0}]},"rootOutput":{"value":42,"z":[false,null,{"a":1.50E+009,"y":-0}]},"session":{"sessionId":"1"},"sessionId":"1","status":"completed"}` + "\n"

@(test)
named_reply_delivers_exact_terminal_envelopes :: proc(t: ^testing.T) {
	cases := [?]struct{status: Named_Reply_Status, kind: runhost.Named_Value, value, want: string}{
		{.Completed, .Object, NAMED_REPLY_OBJECT_FIXTURE, NAMED_REPLY_OBJECT_LINE},
		{.Completed, .Text, "{\"x\":42}\n雪", `{"output":"{\"x\":42}\n雪","rootOutput":"{\"x\":42}\n雪","session":{"sessionId":"1"},"sessionId":"1","status":"completed"}` + "\n"},
		{.Failed, .Absent, "", `{"output":null,"rootOutput":null,"session":{"sessionId":"1"},"sessionId":"1","status":"failed"}` + "\n"},
		{.Cancelled, .Absent, "", `{"output":null,"rootOutput":null,"session":{"sessionId":"1"},"sessionId":"1","status":"cancelled"}` + "\n"},
		{.Timed_Out, .Absent, "", `{"output":null,"rootOutput":null,"session":{"sessionId":"1"},"sessionId":"1","status":"timed_out"}` + "\n"},
	}
	for c in cases {
		sink: Named_Reply_Test_Write
		ok := named_reply_deliver(1, c.status, c.kind, transmute([]u8)c.value, context.allocator, named_reply_test_transfer, &sink)
		testing.expect(t, ok && sink.calls == 1 && sink.diagnostic_used == 0)
		testing.expect_value(t, string(sink.out[:sink.out_used]), c.want)
	}
}

@(test)
named_reply_delivers_bounded_worst_case_text :: proc(t: ^testing.T) {
	raw: [fr.MAX_TEXT_BYTES + 1]u8
	for &b in raw {b = 1}
	sink: Named_Reply_Test_Write
	ok := named_reply_deliver(max(u64), .Completed, .Text, raw[:fr.MAX_TEXT_BYTES], context.allocator, named_reply_test_transfer, &sink)
	if !testing.expect(t, ok && sink.calls == 1 && sink.diagnostic_used == 0) {return}
	prefix :: `{"output":"`
	middle :: `","rootOutput":"`
	suffix :: `","session":{"sessionId":"18446744073709551615"},"sessionId":"18446744073709551615","status":"completed"}` + "\n"
	part_size :: 6 * fr.MAX_TEXT_BYTES
	want_size :: len(prefix) + len(middle) + len(suffix) + 2 * part_size
	if !testing.expect_value(t, sink.out_used, want_size) {return}
	line := string(sink.out[:sink.out_used])
	testing.expect(t, strings.has_prefix(line, prefix) && strings.has_suffix(line, suffix))
	first := line[len(prefix):len(prefix) + part_size]
	second_at :: len(prefix) + part_size + len(middle)
	testing.expect(t, line[len(prefix) + part_size:second_at] == middle)
	testing.expect(t, first == line[second_at:second_at + part_size])
	for i in 0 ..< fr.MAX_TEXT_BYTES {
		at := 6 * i
		if !testing.expect(t, first[at:at + 6] == `\u0001`) {break}
	}

	sink = {}
	ok = named_reply_deliver(1, .Completed, .Text, raw[:], context.allocator, named_reply_test_transfer, &sink)
	testing.expect(t, !ok && sink.calls == 0 && sink.diagnostic_calls == 1)
	testing.expect_value(t, string(sink.diagnostic[:sink.diagnostic_used]), "noko: run: result unavailable\n")
}

@(test)
named_reply_refuses_invalid_projection_without_stdout :: proc(t: ^testing.T) {
	cases := [?]struct{id: u64, status: Named_Reply_Status, kind: runhost.Named_Value, value: string, oom: bool}{
		{0, .Completed, .Text, "private", false},
		{1, .Invalid, .Text, "private", false},
		{1, Named_Reply_Status(255), .Text, "private", false},
		{1, .Completed, .Invalid, "private", false},
		{1, .Completed, runhost.Named_Value(255), "private", false},
		{1, .Completed, .Absent, "", false},
		{1, .Failed, .Text, "private", false},
		{1, .Cancelled, .Absent, "private", false},
		{1, .Completed, .Text, "private\x00text", false},
		{1, .Completed, .Object, `{"private":1,"\u0070rivate":2}`, false},
		{1, .Completed, .Object, `{"private":42}`, true},
	}
	for c in cases {
		sink: Named_Reply_Test_Write
		a := mem.nil_allocator() if c.oom else context.allocator
		ok := named_reply_deliver(c.id, c.status, c.kind, transmute([]u8)c.value, a, named_reply_test_transfer, &sink)
		testing.expect(t, !ok && sink.calls == 0 && sink.out_used == 0 && sink.diagnostic_calls == 1)
		testing.expect_value(t, string(sink.diagnostic[:sink.diagnostic_used]), "noko: run: result unavailable\n")
	}
}

@(test)
named_reply_checks_transfer_progress_and_errno :: proc(t: ^testing.T) {
	sink := Named_Reply_Test_Write{short_first = 11, interrupt_second = true}
	value := transmute([]u8)string(NAMED_REPLY_OBJECT_FIXTURE)
	ok := named_reply_deliver(1, .Completed, .Object, value, context.allocator, named_reply_test_transfer, &sink)
	testing.expect(t, ok && sink.calls == 3 && sink.diagnostic_used == 0)
	testing.expect_value(t, string(sink.out[:sink.out_used]), NAMED_REPLY_OBJECT_LINE)

	for fault in ([?]struct{count: int, err: posix.Errno}{
		{0, .NONE}, {-1, .EPIPE}, {-1, .EIO}, {1000, .NONE},
	}) {
		sink = {short_first = 11, fail_at = 2, fail_count = fault.count, fail_errno = fault.err}
		ok = named_reply_deliver(1, .Completed, .Object, value, context.allocator, named_reply_test_transfer, &sink)
		testing.expect(t, !ok && sink.calls == 2 && sink.diagnostic_calls == 1)
		testing.expect_value(t, string(sink.out[:sink.out_used]), NAMED_REPLY_OBJECT_LINE[:11])
		testing.expect_value(t, string(sink.diagnostic[:sink.diagnostic_used]), "noko: run: write_failed\n")
	}
	sink = {fail_at = 1, fail_count = -1, fail_errno = .EPIPE}
	ok = named_reply_deliver(1, .Completed, .Object, value, context.allocator, named_reply_test_transfer, &sink)
	testing.expect(t, !ok && sink.calls == 1 && sink.out_used == 0 && sink.diagnostic_calls == 1)
	testing.expect_value(t, string(sink.diagnostic[:sink.diagnostic_used]), "noko: run: write_failed\n")
}
