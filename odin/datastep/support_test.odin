#+test
package datastep

import "core:mem"
import "core:strings"
import "core:testing"

// Test-only helper shared by the gather joins.
@(private)
strings_join :: proc(parts: []string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}

@(test)
numbers_compare_and_bound_their_exponent :: proc(t: ^testing.T) {
	cmp :: proc(a, b: string) -> int {
		x, _ := decimal_of(a)
		y, _ := decimal_of(b)
		return decimal_cmp(x, y)
	}
	testing.expect_value(t, cmp("1.0", "1"), 0)
	testing.expect_value(t, cmp("-0", "0.0"), 0)
	testing.expect_value(t, cmp("100", "1e2"), 0)
	testing.expect_value(t, cmp("9007199254740993", "9007199254740992"), 1)
	testing.expect_value(t, cmp("-2", "-1.5"), -1)
	testing.expect_value(t, cmp("0.25", "0.3"), -1)
	_, ok := decimal_of("1e400")
	testing.expect(t, ok)
	_, ok = decimal_of("1e401")
	testing.expect(t, !ok)
	_, ok = decimal_of("10e400")
	testing.expect(t, !ok)
	_, ok = decimal_of("1e-401")
	testing.expect(t, !ok)
}

@(test)
nfd_decomposes_reorders_and_handles_hangul :: proc(t: ^testing.T) {
	w: Work
	work_begin(&w, context.allocator, {}, default_limits())
	defer work_end(&w)
	for row in ([?]struct {input, want: string}{
		{"abc", "abc"},
		{"\u00c5", "A\u030a"},
		{"\uac00", "\u1100\u1161"},
		{"\uac01", "\u1100\u1161\u11a8"},
		{"a\u0301\u0323", "a\u0323\u0301"},
		{"\u212a", "K"},
		{"\u1e09", "c\u0327\u0301"},
	}) {
		got, reason := nfd_of(&w, row.input)
		testing.expect_value(t, reason, Reason.None)
		testing.expect_value(t, got, row.want)
	}
}

@(test)
parser_and_writer_limits :: proc(t: ^testing.T) {
	w: Work
	work_begin(&w, context.allocator, {}, default_limits())
	defer work_end(&w)
	nest :: proc(n: int) -> string {
		return strings_join({strings.repeat("[", n, context.temp_allocator), strings.repeat("]", n, context.temp_allocator)})
	}
	_, r := parse_json(&w, nest(64))
	testing.expect_value(t, r, Reason.None)
	_, r = parse_json(&w, nest(65))
	testing.expect_value(t, r, Reason.Input)
	for bad in ([?]string{``, `{`, `[1,]`, `01`, `1.`, `"\ud800"`, "\"\x01\"", `{"a":1,"a":1}`, `[1] 2`, "\"\xff\""}) {
		_, r = parse_json(&w, bad)
		testing.expect_value(t, r, Reason.Input)
	}
	// The size computed at construction is the length the writer produces.
	v, pr := parse_json(&w, ` { "b" : [ 1.5 , true , false , null , "a\u0001\t" ] , "a" : {} } `)
	testing.expect_value(t, pr, Reason.None)
	out := make([]u8, v.size, context.temp_allocator)
	n, fits := write_value(v, out)
	testing.expect(t, fits && n == v.size)
	testing.expect_value(t, string(out[:n]), `{"a":{},"b":[1.5,true,false,null,"a\u0001\t"]}`)
}

@(private="file")
Poll :: struct {
	calls, after: int,
}

@(private="file")
poll_stop :: proc(ctx: rawptr) -> bool {
	p := (^Poll)(ctx)
	p.calls += 1
	return p.calls > p.after
}

@(test)
output_limit_work_limit_and_stop :: proc(t: ^testing.T) {
	config := `{"payload":{"a":1}}`
	exact: [7]u8
	n, reason := evaluate({op = .Compose, config = config, input = "null"}, exact[:], context.allocator)
	testing.expect_value(t, reason, Reason.None)
	testing.expect_value(t, string(exact[:n]), `{"a":1}`)
	short: [6]u8
	n, reason = evaluate({op = .Compose, config = config, input = "null"}, short[:], context.allocator)
	testing.expect_value(t, reason, Reason.Limit)
	testing.expect_value(t, n, 0)

	out: [64]u8
	small := default_limits()
	small.work = 3
	_, reason = evaluate_with({op = .Compose, config = config, input = "null"}, out[:], context.allocator, small)
	testing.expect_value(t, reason, Reason.Limit)

	// The first poll is at the start, the next before the first transform step.
	poll := Poll{after = 1}
	_, reason = evaluate({op = .Transform, config = `{"input":[1],"steps":[{"take":1}]}`, input = "{}", stop = {&poll, poll_stop}}, out[:], context.allocator)
	testing.expect_value(t, reason, Reason.Cancelled)
	testing.expect_value(t, poll.calls, 2)
}

@(test)
each_schema_keyword_accepts_and_rejects :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, schema, payload: string, want: Reason, loc := #caller_location) {
		config := strings_join({`{"payload":`, payload, `,"jsonSchema":`, schema, `}`})
		out := make([]u8, 512, context.temp_allocator)
		_, reason := evaluate({op = .Compose, config = config, input = "null"}, out, context.allocator)
		testing.expect_value(t, reason, want, loc = loc)
	}
	p :: proc(rule: string) -> string {
		return strings_join({`{"properties":{"v":`, rule, `}}`})
	}
	rows := [?]struct {rule, good, bad: string}{
		{`{"type":"integer"}`, `1.0`, `1.5`},
		{`{"type":["string","null"]}`, `null`, `1`},
		{`{"required":["x"]}`, `{"x":1}`, `{}`},
		{`{"additionalProperties":false,"properties":{"x":{}}}`, `{"x":1}`, `{"y":1}`},
		{`{"additionalProperties":{"type":"number"}}`, `{"y":1}`, `{"y":"1"}`},
		{`{"items":{"type":"boolean"}}`, `[true]`, `[0]`},
		{`{"enum":[1,"a"]}`, `1.0`, `2`},
		{`{"const":{"a":[1]}}`, `{"a":[1]}`, `{"a":[2]}`},
		{`{"minLength":2}`, `"ab"`, `"a"`},
		{`{"maxLength":1}`, `"e\u0301"`, `"ab"`},
		{`{"minimum":2}`, `2`, `1.9999`},
		{`{"maximum":2}`, `2.0`, `2.0001`},
		{`{"minItems":1}`, `[0]`, `[]`},
		{`{"maxItems":1}`, `[0]`, `[0,1]`},
		{`{"uniqueItems":true}`, `[1,2]`, `[1,1.0]`},
		{`{"anyOf":[{"type":"string"},{"type":"null"}]}`, `"x"`, `1`},
		{`{"oneOf":[{"type":"integer"},{"minimum":5}]}`, `1`, `6`},
		{`{"allOf":[{"type":"integer"},{"minimum":5}]}`, `6`, `4`},
		{`{"title":"t","description":"d","$schema":"s"}`, `1`, ``},
	}
	for row in rows {
		check(t, p(row.rule), strings_join({`{"v":`, row.good, `}`}), .None)
		if row.bad != "" {check(t, p(row.rule), strings_join({`{"v":`, row.bad, `}`}), .Schema)}
	}
	for refused in ([?]string{`{"pattern":"a"}`, `{"not":{}}`, `{"multipleOf":2}`, `{"type":"string"}`, `{"minLength":3,"maxLength":2}`, `{"enum":[]}`, `{"additionalProperties":false,"required":["missing"]}`}) {
		check(t, refused, `{}`, .Schema)
	}
}

@(test)
check_config_refuses_before_any_input :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, op: Op, config: string, want: Reason, loc := #caller_location) {
		testing.expect_value(t, check_config(op, config, context.allocator), want, loc = loc)
	}
	check(t, .Select, `{"items":"{{rows}}","whereAll":[{"path":"/s","equals":"open"}],"limit":2}`, .None)
	check(t, .Select, `{"items":[],"whereAl":[]}`, .Config)
	check(t, .Select, `{}`, .Config)
	check(t, .Select, `{"items":[],"sortBy":[{"path":"x"}]}`, .Pointer)
	check(t, .Select, `{"items":[],"limit":10001}`, .Config)
	check(t, .Compose, `{"payload":{"a":"x {{y}}"}}`, .Template)
	check(t, .Compose, `{"payload":{},"jsonSchema":{"pattern":"a"}}`, .Schema)
	check(t, .Compose, `{"payload":[],"jsonSchema":{}}`, .Shape)
	check(t, .Compose, `{"payload":1`, .Config)
	check(t, .Transform, `{"input":"{{x}}","steps":[{"nope":1}]}`, .Config)
	check(t, .Batch, `{"items":[],"bindItems":true}`, .Config)
	check(t, .Batch, `{"items":[],"minItems":2,"maxItems":1}`, .Config)
	check(t, .Batch, `{"items":"{{x}}","size":0}`, .Config)
	check(t, .Gather, `{"groupId":"g","selectedIdsFrom":"/selected"}`, .None)
	check(t, .Gather, `{"groupId":""}`, .Config)
	check(t, .Gather, `{"selectedIdsFrom":"/a"}`, .Config)
	long := strings_join({`{"payload":{"a":"`, strings.repeat("x", MAX_CONFIG_BYTES, context.temp_allocator), `"}}`})
	check(t, .Compose, long, .Limit)
}

@(test)
failure_evidence_holds_fixed_words_only :: proc(t: ^testing.T) {
	dst: [192]u8
	n := render_failure(dst[:], .Select, .Missing)
	testing.expect_value(t, string(dst[:n]), `{"status":"failed","op":"noko/array-select","reason":"missing"}`)
	for op in Op {
		for reason in Reason {
			testing.expect(t, render_failure(dst[:], op, reason) > 0)
		}
	}
	testing.expect_value(t, render_failure(dst[:8], .Select, .Missing), 0)
	for op in Op {
		back, ok := op_of(op_id(op))
		testing.expect(t, ok && back == op)
	}
}

@(private="file")
Failing :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private="file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {return nil, .Out_Of_Memory}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// The first, second and every later allocation of each operation fails once.
// The test allocator reports any leak.
@(test)
every_allocation_failure_is_reported_without_a_leak :: proc(t: ^testing.T) {
	items := [1]string{`[{"id":"a"}]`}
	source := `{"receipt":{"batchDigests":["3f2d3382920cf76f6c108c87a501b0c6742601774c5db8bd3d71732299a9d852"],"context":null,"identityKey":"id","version":1}}`
	rows := [?]Request{
		{op = .Compose, config = `{"payload":{"v":"{{x}}"},"jsonSchema":{"type":"object"}}`, input = `{"x":[1]}`},
		{op = .Transform, config = `{"input":[{"k":"\u00e9"}],"steps":[{"unique":"/k"},{"map":{"v":"/k"}},{"filter":{"path":"/v","equals":"e\u0301"}},{"project":{"a":"/0"}}]}`, input = `{}`},
		{op = .Select, config = `{"items":[{"s":"b"},{"s":"a"}],"whereAll":[{"path":"/s","in":["a","b"]}],"sortBy":[{"path":"/s","rank":["a"]}]}`, input = `{}`},
		{op = .Batch, config = `{"items":[{"id":"a"}],"bindItems":true,"uniqueBy":"id"}`, input = `{}`},
		{op = .Gather, config = `{"groupId":"g","selectedIdsFrom":"/s","join":"{{input}}"}`, input = `["{\"s\":[\"a\"]}"]`, join = Join_Source{"g", source, items[:]}},
	}
	out := make([]u8, 1024, context.temp_allocator)
	for request, row in rows {
		// The last transform step needs an object, so that row ends in Shape.
		final := Reason.Shape if row == 1 else Reason.None
		for limit := 0; limit < 4096; limit += 1 {
			state := Failing{context.allocator, limit}
			_, reason := evaluate(request, out, {failing_proc, &state})
			if reason == final {break}
			testing.expect_value(t, reason, Reason.Out_Of_Memory)
			if reason != .Out_Of_Memory {break}
		}
		testing.expect(t, check_config(request.op, request.config, context.allocator) == .None || row == 1)
	}
	for limit := 0; limit < 4096; limit += 1 {
		state := Failing{context.allocator, limit}
		reason := check_config(.Select, `{"items":[],"sortBy":[{"path":"/a","rank":["x"]}]}`, {failing_proc, &state})
		if reason == .None {break}
		testing.expect_value(t, reason, Reason.Out_Of_Memory)
		if reason != .Out_Of_Memory {break}
	}
}

// Every item reads its bounds again. A long spelling of zero costs that much
// each time, and the work budget and the stop poll both see it.
@(test)
repeated_bound_scans_are_work :: proc(t: ^testing.T) {
	ITEMS :: 100
	PADDING :: 6400
	list :: proc(item: string) -> string {
		items := make([]string, ITEMS, context.temp_allocator)
		for &slot in items {slot = item}
		return strings.join(items, ",", context.temp_allocator)
	}
	config :: proc(item, keyword, bound: string) -> string {
		return strings_join({`{"payload":{"xs":[`, list(item), `]},"jsonSchema":{"properties":{"xs":{"items":{"`, keyword, `":`, bound, `}}}}}`})
	}
	run :: proc(text: string, limits: Limits, stop: Stop = {}) -> Reason {
		out: [1024]u8
		_, reason := evaluate_with({op = .Compose, config = text, input = "null", stop = stop}, out[:], context.allocator, limits)
		return reason
	}
	defer free_all(context.temp_allocator)
	long := strings_join({"0.", strings.repeat("0", PADDING, context.temp_allocator)})
	// Parsing reads the long bound once, about PADDING/64 = 101 ticks. The items
	// read it ITEMS times, more than 10000 ticks.
	tight := default_limits()
	tight.work = 5000
	for keyword in ([?]string{"minimum", "maximum"}) {
		short, padded := config("0", keyword, "0"), config("0", keyword, long)
		testing.expectf(t, run(short, tight) == .None, "%s: the short bound", keyword)
		testing.expectf(t, run(padded, tight) == .Limit, "%s: the padded bound is not paid for", keyword)
		testing.expectf(t, run(padded, default_limits()) == .None, "%s: the decision changed", keyword)

		// Stop one poll after all the polls of the short evaluation.
		count := Poll{after = max(int)}
		testing.expect_value(t, run(short, default_limits(), {&count, poll_stop}), Reason.None)
		same := Poll{after = count.calls}
		testing.expect_value(t, run(short, default_limits(), {&same, poll_stop}), Reason.None)
		late := Poll{after = count.calls}
		testing.expect_value(t, run(padded, default_limits(), {&late, poll_stop}), Reason.Cancelled)

		// The decisions themselves: signed zero is inside, one step past is not.
		testing.expect_value(t, run(config("-0", keyword, long), default_limits()), Reason.None)
		outside := "-1" if keyword == "minimum" else "1"
		testing.expect_value(t, run(config(outside, keyword, long), default_limits()), Reason.Schema)
	}
}

// One spelling of 196608 bytes is about 3072 ticks. The stop holds at the first
// poll and ends the scan at the second, so the polls fall inside the one scan.
@(test)
a_single_long_number_is_polled_as_it_is_read :: proc(t: ^testing.T) {
	ZEROS :: 196_608
	defer free_all(context.temp_allocator)
	parsed: Work
	work_begin(&parsed, context.allocator, {}, default_limits())
	defer work_end(&parsed)
	zero, zr := parse_json(&parsed, "0")
	testing.expect_value(t, zr, Reason.None)
	long := strings_join({"0.", strings.repeat("0", ZEROS, context.temp_allocator)})
	for keyword in ([?]string{"minimum", "maximum"}) {
		schema, sr := parse_json(&parsed, strings_join({`{"`, keyword, `":`, long, `}`}))
		testing.expect_value(t, sr, Reason.None)
		if zr != .None || sr != .None {return}
		poll := Poll{after = 1}
		w: Work
		work_begin(&w, context.allocator, {&poll, poll_stop}, default_limits())
		ok, r := validate_schema(&w, schema, zero)
		testing.expectf(t, !ok && r == .Cancelled, "%s: %v", keyword, r)
		testing.expect_value(t, poll.calls, 2)
		testing.expectf(t, w.ticks < ZEROS/64, "%s: charged %d ticks before the stop", keyword, w.ticks)
		work_end(&w)
	}
}

// Two normalized integers of 196608 digits: a comparison reads twice that, about
// 6144 ticks. Nothing is parsed or normalized under the measured Work.
@(test)
a_long_comparison_is_charged_and_polled :: proc(t: ^testing.T) {
	DIGITS :: 196_608
	defer free_all(context.temp_allocator)
	ones := strings.repeat("1", DIGITS-1, context.temp_allocator)
	a, a_ok := decimal_of(strings_join({ones, "1"}))
	b, b_ok := decimal_of(strings_join({ones, "2"}))
	testing.expect(t, a_ok && b_ok)
	testing.expect_value(t, a.count, DIGITS)

	compare :: proc(x, y: Decimal, limits: Limits, stop: Stop = {}) -> (order: int, r: Reason, ticks: int) {
		w: Work
		work_begin(&w, context.allocator, stop, limits)
		defer work_end(&w)
		order, r = decimal_compare(&w, x, y)
		ticks = w.ticks
		return
	}
	order, r, ticks := compare(a, a, default_limits())
	testing.expect(t, order == 0 && r == .None)
	testing.expect(t, ticks >= DIGITS/32)
	order, r, _ = compare(a, b, default_limits())
	testing.expect(t, order == -1 && r == .None)
	order, r, _ = compare(b, a, default_limits())
	testing.expect(t, order == 1 && r == .None)

	poll := Poll{after = 1}
	_, r, ticks = compare(a, a, default_limits(), {&poll, poll_stop})
	testing.expect_value(t, r, Reason.Cancelled)
	testing.expect_value(t, poll.calls, 2)
	testing.expect(t, ticks < DIGITS/32)

	tight := default_limits()
	tight.work = 100
	_, r, ticks = compare(a, a, tight)
	testing.expect_value(t, r, Reason.Limit)
	testing.expect(t, ticks <= 100)
}
