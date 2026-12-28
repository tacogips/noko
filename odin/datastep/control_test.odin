#+test
package datastep

import "core:mem"
import "core:testing"

@(private = "file")
CONTROL_REQUESTS :: [?]Request {
	{op = .Record_Manifest, config = `{"action":"admit","value":{"entries":[{"key":"a","version":"1","value":5}],"available":[{"key":"a","version":"1","payload":"漢"}]},"postprocess":[{"pick":"/records"}]}`, input = "{}"},
	{op = .Utterance_Match, config = `{"options":{"text":"ＨＥＹ、Turn on on!","wakePhrases":["hey"],"intents":[{"id":"behind","patterns":["(?<=TURN)ON"]},{"id":"capture","patterns":["^turn(on)\\1$"]}]}}`, input = "{}"},
	{op = .Progress_Tracker, config = `{"mode":"identity-sweep","event":{"accepted":true,"published":true,"proofs":[{"identity":"a","token":"one"}]}}`, input = "{}"},
	{op = .Time_Signal, config = `{"intervalMinutes":5.0}`, input = `{"scheduledAt":"2024-03-10T07:00:00.123Z","timezone":"America/New_York"}`},
}

@(test)
control_ids_and_closed_validation :: proc(t: ^testing.T) {
	ids := [?]string{"noko/record-manifest","noko/utterance-match","noko/progress-tracker","noko/time-signal"}
	for request, i in CONTROL_REQUESTS {
		op, known := op_of(ids[i])
		testing.expect(t, known && op == request.op && int(op) == 5+i && op_id(op) == ids[i])
		testing.expect_value(t, check_config(op, request.config, context.allocator), Reason.None)
	}
	_, alias := op_of("record-manifest")
	testing.expect(t, !alias)
	Refusal :: struct {op: Op, config: string, reason: Reason}
	for bad in ([?]Refusal{
		{.Record_Manifest, `{"action":"partition","value":{"entries":"{{rows}}","availableKeys":9}}`, .Shape},
		{.Record_Manifest, `{"action":"admit","value":{"entries":"{{rows}}","available":[],"maximumItems":0}}`, .Config},
		{.Record_Manifest, `{"action":"recover","value":{"entries":"{{rows}}","requestedKeys":[],"returnedKeys":[],"availableKeys":[],"pendingKeys":[],"context":{"cursor":2},"expectedContext":{"cursor":3}}}`, .Identity},
		{.Record_Manifest, `{"action":"partition","value":{"entries":[],"availableKeys":[]},"postprocess":[{"pick":"{{path}}"},{"unsupported":true}]}`, .Config},
		{.Utterance_Match, `{"options":{"text":"{{value}}","wakePhrases":[" 、 "],"requireWakePhrase":false}}`, .Config},
		{.Utterance_Match, `{"options":{"text":"{{value}}","wakePhrases":["hi"],"intents":[{"id":"a","patterns":["{{p}}","["]}]}}`, .Config},
		{.Progress_Tracker, `{"mode":"round-robin","items":[{"id":"a","eligible":"{{ok}}"},{"id":"a","eligible":true}]}`, .Identity},
		{.Progress_Tracker, `{"mode":"identity-sweep","event":{"identity":"{{id}}","boundary":0}}`, .Config},
		{.Time_Signal, `{"intervalMinutes":"{{value}}"}`, .Config},
		{.Time_Signal, `{"intervalMinutes":1,"intervalMinutes":2}`, .Config},
		{.Time_Signal, `{"version":1}`, .Config},
	}) {
		testing.expect_value(t, check_config(bad.op, bad.config, context.allocator), bad.reason)
	}
	for request, i in CONTROL_REQUESTS {
		r := request
		if r.op == .Time_Signal {
			r.input_as = .Text
		} else {
			members := [?]string{`{"action":"partition","value":"{{input}}"}`,
				`{"options":"{{input}}"}`, `{"mode":"{{input}}"}`}
			r.config, r.input = members[i], "[]"
			testing.expect_value(t, check_config(r.op, r.config, context.allocator), Reason.None)
		}
		out: [512]u8
		n, reason := evaluate(r, out[:], context.allocator)
		testing.expect(t, n == 0 && (reason == .Shape || reason == .Config))
	}
}

@(private = "file")
Control_Fail :: struct {backing: mem.Allocator, left: int}

@(private = "file")
control_fail_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                           old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^Control_Fail)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {return nil, .Out_Of_Memory}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
control_allocations_and_whole_publication :: proc(t: ^testing.T) {
	for request in CONTROL_REQUESTS {
		out, full: [1024]u8
		length, result := evaluate(request, full[:], context.allocator)
		if !testing.expect(t, result == .None && length > 0) {continue}
		n, r := evaluate(request, out[:length], context.allocator)
		testing.expect(t, n == length && r == .None && string(out[:n]) == string(full[:length]))
		out = {}
		n, r = evaluate(request, out[:length-1], context.allocator)
		testing.expect(t, n == 0 && r == .Limit && out == ([1024]u8{}))
		for static in ([2]bool{false, true}) {
			success := false
			for fail_at in 0..<128 {
				track: mem.Tracking_Allocator
				mem.tracking_allocator_init(&track, context.allocator)
				defer mem.tracking_allocator_destroy(&track)
				state := Control_Fail{mem.tracking_allocator(&track), fail_at}
				a := mem.Allocator{control_fail_alloc, &state}
				out = {}
				n = 0
				if static {r = check_config(request.op, request.config, a)} else {n, r = evaluate(request, out[:], a)}
				testing.expect(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0)
				if r == .None {success = true; break}
				testing.expect(t, n == 0 && r == .Out_Of_Memory && out == ([1024]u8{}))
			}
			testing.expect(t, success)
		}
	}
}

@(private = "file")
control_stop :: proc(ctx: rawptr) -> bool {
	polls := (^int)(ctx)
	polls^ += 1
	return true
}

@(private = "file")
control_op_from_values :: proc(w: ^Work, request: Request, config, input: ^Value) -> (^Value, Reason) {
	#partial switch request.op {
	case .Record_Manifest: return op_record_manifest(w, config)
	case .Utterance_Match: return op_utterance_match(w, config)
	case .Progress_Tracker: return op_progress_tracker(w, config)
	case .Time_Signal: return op_time_signal(w, config, input)
	}
	return nil, .Config
}

@(test)
control_action_work_is_charged_and_polled :: proc(t: ^testing.T) {
	for request in CONTROL_REQUESTS {
		parsed: Work
		work_begin(&parsed, context.allocator, {}, default_limits())
		defer work_end(&parsed)
		config, r := parse_json(&parsed, request.config)
		input, ir := parse_json(&parsed, request.input)
		if !testing.expect(t, r == .None && ir == .None) {continue}
		w: Work
		work_begin(&w, context.allocator, {}, default_limits())
		_, normal := control_op_from_values(&w, request, config, input)
		total := w.ticks
		work_end(&w)
		if !testing.expect(t, normal == .None && total > 1) {continue}

		limited := default_limits()
		limited.work = 1
		work_begin(&w, context.allocator, {}, limited)
		v, reason := control_op_from_values(&w, request, config, input)
		testing.expectf(t, v == nil && reason == .Limit, "%v: %v", request.op, reason)
		work_end(&w)

		polls := 0
		work_begin(&w, context.allocator, {&polls, control_stop}, default_limits())
		w.polled = 1023
		v, reason = control_op_from_values(&w, request, config, input)
		testing.expect(t, v == nil && reason == .Cancelled && polls == 1)
		work_end(&w)
	}
}
