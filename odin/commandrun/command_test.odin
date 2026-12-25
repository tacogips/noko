#+test
package commandrun

import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
capture_of :: proc(c: ^Capture, data: string) {
	c^ = {}
	capture_add(c, transmute([]u8)data)
}

@(test)
result_forms :: proc(t: ^testing.T) {
	c := new(Capture)
	defer free(c)
	dst: [RESULT_BYTES]u8
	capture_of(c, "hello\n")
	n, failed, ok := render_result(dst[:], .Stdout, false, {kind = .Exited}, c)
	testing.expect(t, ok && !failed && string(dst[:n]) == "hello")
	n, failed, ok = render_result(dst[:], .Status, false, {kind = .Exited}, c)
	testing.expect(t, ok && !failed && string(dst[:n]) == "exited:0")
	n, failed, ok = render_result(dst[:], .Report, false, {kind = .Exited}, c)
	testing.expect_value(t, string(dst[:n]), `{"status":"exited","code":0,"stdoutBytes":6,"stdoutTruncated":false,"stdoutReplaced":false,"stdout":"hello\n"}`)
	// A nonzero end fails under success and is a value under any.
	n, failed, ok = render_result(dst[:], .Status, false, {kind = .Exited, code = 3}, c)
	testing.expect(t, ok && failed && strings.has_prefix(string(dst[:n]), `{"status":"exited","code":3,`))
	n, failed, ok = render_result(dst[:], .Status, true, {kind = .Exited, code = 3}, c)
	testing.expect(t, ok && !failed && string(dst[:n]) == "exited:3")
	n, _, _ = render_result(dst[:], .Status, true, {kind = .Signalled, code = 9}, c)
	testing.expect_value(t, string(dst[:n]), "signalled:9")
	n, _, _ = render_result(dst[:], .Status, true, {kind = .Spawn_Failed, stage = .Exec, code = 2}, c)
	testing.expect_value(t, string(dst[:n]), "spawn_failed:exec:2")
	n, _, _ = render_result(dst[:], .Status, true, {kind = .Timed_Out, timeout_ms = 5}, c)
	testing.expect_value(t, string(dst[:n]), "timed_out")
	n, _, _ = render_result(dst[:], .Report, true, {kind = .Timed_Out, timeout_ms = 5}, c)
	testing.expect(t, strings.has_prefix(string(dst[:n]), `{"status":"timed_out","timeoutMs":5,`))
}

@(test)
stdout_form_refuses_what_is_not_text :: proc(t: ^testing.T) {
	c := new(Capture)
	defer free(c)
	dst: [RESULT_BYTES]u8
	for bad in ([?]string{"", "\n", "  \n", "a\x00b", "\xff"}) {
		capture_of(c, bad)
		_, failed, ok := render_result(dst[:], .Stdout, false, {kind = .Exited}, c)
		testing.expect(t, ok && failed)
	}
}

@(test)
limits_are_stated :: proc(t: ^testing.T) {
	c := new(Capture)
	defer free(c)
	dst: [RESULT_BYTES]u8
	// 4096 bytes and one LF fit; one more byte does not.
	full := strings.repeat("x", RESULT_BYTES)
	defer delete(full)
	with_lf := strings.concatenate({full, "\n"})
	defer delete(with_lf)
	capture_of(c, with_lf)
	n, failed, ok := render_result(dst[:], .Stdout, false, {kind = .Exited}, c)
	testing.expect(t, ok && !failed && n == RESULT_BYTES)
	longer := strings.concatenate({full, "yz"})
	defer delete(longer)
	capture_of(c, longer)
	n, failed, ok = render_result(dst[:], .Stdout, false, {kind = .Exited}, c)
	testing.expect(t, ok && failed)
	testing.expect(t, strings.contains(string(dst[:n]), `"stdoutBytes":4098,"stdoutTruncated":true`))
	testing.expect(t, n <= RESULT_BYTES)
}

@(test)
a_character_split_at_the_cut_is_dropped_and_invalid_bytes_are_replaced :: proc(t: ^testing.T) {
	c := new(Capture)
	defer free(c)
	dst: [RESULT_BYTES]u8
	capture_of(c, "a\xffb")
	n, _, _ := render_result(dst[:], .Report, false, {kind = .Exited}, c)
	testing.expect(t, strings.contains(string(dst[:n]), `"stdoutReplaced":true,"stdout":"a` + "\ufffd" + `b"}`))
	head := strings.repeat("y", KEEP_BYTES - 1)
	defer delete(head)
	split := strings.concatenate({head, "é and more"})
	defer delete(split)
	capture_of(c, split)
	n, _, _ = render_result(dst[:], .Report, false, {kind = .Exited}, c)
	testing.expect(t, strings.contains(string(dst[:n]), `"stdoutTruncated":true,"stdoutReplaced":false`))
}

@(test)
secrets_are_masked_wherever_they_start :: proc(t: ^testing.T) {
	c := new(Capture)
	defer free(c)
	secret := "SECRETVALUE"
	for offset in 4085 ..= 4100 {
		lead := strings.repeat("p", offset)
		text := strings.concatenate({lead, secret, "tail"})
		capture_of(c, text)
		mask_secrets(c, {secret})
		dst: [RESULT_BYTES]u8
		n, _, _ := render_result(dst[:], .Report, false, {kind = .Exited}, c)
		testing.expect(t, !strings.contains(string(dst[:n]), "SECR"))
		// No byte of the secret survives anywhere in the window a result can use,
		// even when the secret runs past it.
		for i in offset ..< min(c.n, KEEP_BYTES) {
			if i < offset + len(secret) {testing.expect(t, c.data[i] == '*')}
		}
		delete(lead)
		delete(text)
	}
	// Overlapping secrets are both covered.
	capture_of(c, "abcdefgh12345678")
	mask_secrets(c, {"abcdefgh12", "gh12345678"})
	testing.expect_value(t, string(c.data[:c.n]), "****************")
}

@(test)
report_metadata_stops_before_the_output :: proc(t: ^testing.T) {
	prefix, ok := report_metadata(transmute([]u8)string(`{"status":"exited","code":1,"stdout":"x"}`))
	testing.expect(t, ok && prefix == `{"status":"exited","code":1`)
	_, ok = report_metadata(transmute([]u8)string("plain text"))
	testing.expect(t, !ok)
}

@(private = "file")
sample_request :: proc() -> Request {
	@(static) argv := [?]string{"/bin/echo", "a b", "$HOME", ";", ""}
	@(static) env := [?]Env_Entry{{"A", "1"}, {"B", ""}}
	@(static) stdin := [?]u8{'i', 'n', 0}
	return {argv = argv[:], cwd = "/tmp", env = env[:], stdin = stdin[:]}
}

@(test)
request_round_trip_and_refusals :: proc(t: ^testing.T) {
	r := sample_request()
	buf: [512]u8
	n, ok := encode_request(buf[:], r)
	testing.expect(t, ok)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	back, good := decode_request(buf[:n], a)
	testing.expect(t, good && len(back.argv) == 5 && back.argv[2] == "$HOME" && back.argv[4] == "" &&
		back.cwd == "/tmp" && len(back.env) == 2 && string(back.stdin) == "in\x00")
	// Every prefix and one trailing byte are refused.
	for i in 0 ..< n {
		_, bad := decode_request(buf[:i], a)
		testing.expect(t, !bad)
	}
	_, bad := decode_request(buf[:n + 1], a)
	testing.expect(t, !bad)
	// Each length one over its limit is refused at the source.
	long := strings.repeat("z", MAX_ARG + 1, a)
	over := [?]string{"/bin/echo", long}
	_, fits := request_size({argv = over[:], cwd = "/"})
	testing.expect(t, !fits)
	relative := [?]string{"echo"}
	_, fits = request_size({argv = relative[:], cwd = "/"})
	testing.expect(t, !fits)
}

@(test)
frames_survive_any_split :: proc(t: ^testing.T) {
	stream: [64]u8
	n := 0
	head: [FRAME_HEAD]u8
	frame_head(&head, 'H', len(HELLO))
	n += copy(stream[n:], head[:])
	n += copy(stream[n:], HELLO)
	frame_head(&head, 'X', END_SIZE)
	n += copy(stream[n:], head[:])
	end: [END_SIZE]u8
	encode_end(&end, {kind = .Spawn_Failed, stage = .Chdir, code = 2})
	n += copy(stream[n:], end[:])
	for split in 1 ..< n {
		r: Frame_Reader
		tags: [2]u8
		seen := 0
		for part in ([2][]u8{stream[:split], stream[split:n]}) {
			at := 0
			for at < len(part) {
				used, frame, status := frame_push(&r, part[at:])
				at += used
				testing.expect(t, status != .Bad)
				if status == .Ready {
					tags[seen] = frame.tag
					if frame.tag == 'X' {
						e, ok := decode_end(frame.data)
						testing.expect(t, ok && e.stage == .Chdir && e.code == 2)
					}
					seen += 1
				}
			}
		}
		testing.expect(t, seen == 2 && tags == {'H', 'X'})
	}
	r: Frame_Reader
	_, _, status := frame_push(&r, {'Z', 1, 0, 0, 0})
	testing.expect_value(t, status, Frame_Status.Bad)
}

@(test)
guard_decisions_are_the_whole_table :: proc(t: ^testing.T) {
	Row :: struct {phase: Guard_Phase, event: Guard_Event, next: Guard_Phase, action: Guard_Action}
	listed := [?]Row{
		{.Reading, .Request_Ok, .Running, .Spawn},
		{.Reading, .Request_Bad, .Done, .Exit},
		{.Reading, .Owner_Gone, .Done, .Exit},
		{.Reading, .Stop, .Done, .Exit},
		{.Running, .Spawn_Failed, .Done, .Report},
		{.Running, .Child_Ended, .Done, .Report},
		{.Running, .Stop, .Stopping, .Term_Group},
		{.Running, .Owner_Gone, .Done, .Kill_Group},
		{.Stopping, .Child_Ended, .Done, .Report},
		{.Stopping, .Stop, .Stopping, .None},
		{.Stopping, .Owner_Gone, .Done, .Kill_Group},
		{.Stopping, .Grace_Over, .Done, .Kill_Group},
	}
	pairs := 0
	for phase in Guard_Phase {
		for event in Guard_Event {
			next, action := guard_step(phase, event)
			want := Row{phase, event, .Done, .Kill_Group}
			for row in listed {
				if row.phase == phase && row.event == event {want = row}
			}
			testing.expect(t, next == want.next && action == want.action)
			pairs += 1
		}
	}
	testing.expect_value(t, pairs, 28)
}

@(test)
the_sink_sees_every_byte :: proc(t: ^testing.T) {
	seen := 0
	c := new(Capture)
	defer free(c)
	c.sink = proc(ctx: rawptr, data: []u8) {(^int)(ctx)^ += len(data)}
	c.sink_ctx = &seen
	part: [3000]u8
	for _ in 0 ..< 3 {capture_add(c, part[:])}
	testing.expect_value(t, seen, 9000)
	testing.expect_value(t, c.n, CAPTURE_BYTES)
	testing.expect_value(t, c.total, u64(9000))
}
