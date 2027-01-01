#+test
package noderun

import fpl "../flowplan"
import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
parsed :: proc(t: ^testing.T, spelling: Spelling, tail: []string, want: Failure, name := "") {
	req := new(Request)
	defer free(req)
	got := parse(spelling, tail, req)
	testing.expect_value(t, got.failure, want)
	testing.expect_value(t, got.name, name)
}

@(test)
parse_failures_are_equal_under_both_spellings :: proc(t: ^testing.T) {
	for spelling in Spelling {
		parsed(t, spelling, {}, .Missing_Id)
		parsed(t, spelling, {"pass", "extra"}, .Invalid_Arguments)
		parsed(t, spelling, {"pass", "-v"}, .Invalid_Arguments)
		parsed(t, spelling, {"pass", "--"}, .Invalid_Arguments)
		parsed(t, spelling, {"pass", "--config="}, .Invalid_Arguments)
		parsed(t, spelling, {"pass", "--config"}, .Missing_Value, "config")
		parsed(t, spelling, {"pass", "--config", "--env"}, .Missing_Value, "config")
		parsed(t, spelling, {"pass", "--store", "x"}, .Invalid_Option, "store")
		parsed(t, spelling, {"pass", "--Store=x"}, .Invalid_Arguments)
		parsed(t, spelling, {"pass", "--output", "table"}, .Invalid_Option, "output")
		parsed(t, spelling, {"pass", "--sandbox", "Auto"}, .Invalid_Option, "sandbox")
		parsed(t, spelling, {"pass", "--sandbox-plugin-max-tier=root"}, .Invalid_Option, "sandbox-plugin-max-tier")
		parsed(t, spelling, {"demo/send", "--plugins", "/project"}, .Unsupported)
		parsed(t, spelling, {"demo/send", "--authorize-launch"}, .Unsupported)
		for o in Option {
			if o == .Allow_Bin || o == .Deny_Bin {
				continue
			}
			if o == .Authorize_Launch {
				parsed(t, spelling, {"pass", "--authorize-launch", "--authorize-launch"}, .Duplicate_Option, option_name(o))
				parsed(t, spelling, {"pass", "--authorize-launch=true"}, .Invalid_Option, option_name(o))
				continue
			}
			value := "json" if o == .Output else "auto" if o == .Sandbox else "read" if o == .Max_Tier else "{}"
			flag := strings.concatenate({"--", option_name(o)})
			attached := strings.concatenate({flag, "=", value})
			parsed(t, spelling, {"pass", flag, value, attached}, .Duplicate_Option, option_name(o))
			parsed(t, spelling, {attached, "pass", attached}, .Duplicate_Option, option_name(o))
			delete(flag)
			delete(attached)
		}
	}
}

@(test)
parse_keeps_bin_lists_bytes_and_help_rules :: proc(t: ^testing.T) {
	req := new(Request)
	defer free(req)
	got := parse(.Rrun, {"--sandbox-allow-plugin-bin", "b", "--sandbox-deny-plugin-bin=a=b", "pass", "--sandbox-allow-plugin-bin", "b", "--sandbox-deny-plugin-bin", "b"}, req)
	testing.expect_value(t, got.failure, Failure.None)
	testing.expect_value(t, req.allow_n, 2)
	testing.expect_value(t, req.allow[1], "b")
	testing.expect_value(t, req.deny_n, 2)
	testing.expect_value(t, req.deny[0], "a=b")
	testing.expect(t, parse(.Node_Run, {"x", "--config", "--help"}, req).help)
	testing.expect(t, parse(.Node_Run, {"-h", "--bad"}, req).help)
	testing.expect(t, parse(.Rrun, {"--help"}, req).help)
	testing.expect(t, !parse(.Rrun, {"x", "--help"}, req).help)
	long := make([]string, MAX_TOKENS + 1)
	defer delete(long)
	for &v in long {
		v = "--sandbox-allow-plugin-bin=x"
	}
	parsed(t, .Rrun, long, .Invalid_Arguments)
	testing.expect_value(t, parse(.Rrun, long[:MAX_TOKENS], req).failure, Failure.Missing_Id)
	for spelling in Spelling {
		tails := [2][6]string{
			{"demo/send", "--plugins", "/project", "--authorize-launch", "--output", "json"},
			{"--authorize-launch", "--plugins", "/project", "demo/send", "--output", "json"},
		}
		for &tail in tails {
			testing.expect_value(t, parse(spelling, tail[:], req).failure, Failure.None)
			testing.expect_value(t, req.id, "demo/send")
			testing.expect_value(t, req.values[.Plugins], "/project")
			p, failure := prepare(req, &Inputs{}, context.allocator)
			defer prepared_destroy(&p)
			testing.expect_value(t, failure, Failure.Unsupported)
		}
	}
	wide := make([]u8, MAX_TAIL_BYTES + 1)
	defer delete(wide)
	for &b in wide {
		b = 'x'
	}
	testing.expect_value(t, parse(.Rrun, {string(wide[:MAX_TAIL_BYTES])}, req).failure, Failure.None)
	parsed(t, .Rrun, {string(wide)}, .Invalid_Arguments)
	parsed(t, .Rrun, {"x", string(wide[:MAX_TAIL_BYTES])}, .Invalid_Arguments)
}

@(private = "file")
admitted :: proc(t: ^testing.T, id: string, variables, config: string, want: Failure) -> string {
	req := new(Request)
	defer free(req)
	testing.expect_value(t, parse(.Rrun, {id}, req).failure, Failure.None)
	inputs: Inputs
	defer inputs_destroy(&inputs)
	if len(variables) > 0 {
		testing.expect_value(t, decode_field(&inputs, .Variables, transmute([]u8)variables, context.allocator), Failure.None)
	}
	if len(config) > 0 {
		testing.expect_value(t, decode_field(&inputs, .Config, transmute([]u8)config, context.allocator), Failure.None)
	}
	p, failure := prepare(req, &inputs, context.allocator)
	defer prepared_destroy(&p)
	testing.expect_value(t, failure, want)
	return strings.clone(string(p.source), context.temp_allocator)
}

@(test)
plans_encode_user_data_and_admit_only_builtins :: proc(t: ^testing.T) {
	source := admitted(t, "pass", `{"z":[3,false,null],"a":{"q":"雪"}}`, "", .None)
	testing.expect(t, strings.contains(source, `"text":"{\"a\":{\"q\":\"雪\"},\"z\":[3,false,null]}"`))
	source = admitted(t, "literal", "", `{"text":"a\"}],\n{"}`, .None)
	testing.expect(t, strings.contains(source, `"text":"a\"}],\n{"`))
	_ = admitted(t, "fail", "", "", .None)
	_ = admitted(t, "agent", "", "", .Unsupported)
	_ = admitted(t, "/bin/sh", "", "", .Unsupported)
	_ = admitted(t, "Pass", "", "", .Unsupported)
	_ = admitted(t, "literal", "", "", .Invalid_Config)
	_ = admitted(t, "literal", "", `{"text":"  "}`, .Invalid_Config)
	_ = admitted(t, "literal", "", `{"text":"a","other":1}`, .Invalid_Config)
	_ = admitted(t, "literal", `{"a":1}`, `{"text":"a"}`, .Unsupported)
	_ = admitted(t, "pass", "", `{"text":"a"}`, .Invalid_Config)
	_ = admitted(t, "pass", "", `[]`, .Invalid_Config)
}

@(private = "file")
decoded :: proc(t: ^testing.T, f: Field, data: string, want: Failure) {
	inputs: Inputs
	defer inputs_destroy(&inputs)
	testing.expect_value(t, decode_field(&inputs, f, transmute([]u8)data, context.allocator), want)
}

@(test)
decoding_rejects_ambiguous_and_lossy_input :: proc(t: ^testing.T) {
	bad := [?]string{"", "{", `{"a":1,}`, `{"a":1} x`, `{"a":1,"a":2}`, `{"a":1,"\u0061":2}`, `{"a":"\x"}`, `{"a":"\ud800"}`, `{"a":01}`, `{"a":1.}`, "{\"a\":\"\t\"}", "{\"a\":\"\xff\"}"}
	for data in bad {
		decoded(t, .Variables, data, .Invalid_Input)
		decoded(t, .Sandbox_Options, data, .Sandbox_Options)
	}
	decoded(t, .Variables, `[1]`, .Variables_Not_Object)
	decoded(t, .Variables, `{"n":123456789012345678901234567890}`, .None)
	decoded(t, .Env, `{"A":1}`, .Env_Shape)
	decoded(t, .Sandbox_Options, `{"timeoutMs":18446744073709551615}`, .None)
	for data in ([?]string{`{"timeoutMs":18446744073709551616}`, `{"timeoutMs":0}`, `{"timeoutMs":1.0}`, `{"timeoutMs":1e3}`, `{"timeoutMs":-1}`, `{"x":1}`}) {
		decoded(t, .Sandbox_Options, data, .Sandbox_Options)
	}
	deep := strings.concatenate({strings.repeat("[", MAX_DEPTH, context.temp_allocator), strings.repeat("]", MAX_DEPTH, context.temp_allocator)}, context.temp_allocator)
	decoded(t, .Config, deep, .None)
	over := strings.concatenate({"[", deep, "]"}, context.temp_allocator)
	decoded(t, .Config, over, .Invalid_Input)
	big := make([]u8, MAX_INPUT_BYTES + 1)
	defer delete(big)
	for &b in big {
		b = ' '
	}
	big[0], big[1] = '{', '}'
	decoded(t, .Variables, string(big[:MAX_INPUT_BYTES]), .None)
	decoded(t, .Variables, string(big), .Invalid_Input)
}

@(test)
projection_requires_complete_evidence :: proc(t: ^testing.T) {
	full := Evidence{true, true, true, true, true, .Succeeded, true}
	outcome, has := project(full)
	testing.expect(t, outcome == .Completed && has)
	for k in 0 ..< 6 {
		e := full
		switch k {
		case 0: e.confirmed = false
		case 1: e.same_run = false
		case 2: e.same_definition = false
		case 3: e.same_revision = false
		case 4: e.same_terminal = false
		case 5: e.output_verified = false
		}
		o, h := project(e)
		testing.expect(t, o == .Unconfirmed && !h)
	}
	full.cause = .Failed
	outcome, has = project(full)
	testing.expect(t, outcome == .Failed && !has)
	full.cause = .Cancelled
	outcome, has = project(full)
	testing.expect(t, outcome == .Cancelled && !has)
	full.cause = .None
	outcome, has = project(full)
	testing.expect(t, outcome == .Unconfirmed && !has)
}

@(test)
create_permission_is_spent_once :: proc(t: ^testing.T) {
	good := Facts{true, true, true, true, true, true, true, false}
	g: Gate
	testing.expect(t, admit_create(&g, good))
	testing.expect(t, !admit_create(&g, good))
	testing.expect_value(t, g.creates, 1)
	bad := good
	bad.cancelled = true
	g = {}
	testing.expect(t, !admit_create(&g, bad))
	testing.expect(t, !admit_create(&g, good))
	testing.expect_value(t, g.creates, 0)
	// Each fact alone refuses the create and spends the permission.
	for k in 0 ..< 8 {
		one := good
		switch k {
		case 0: one.selection_supported = false
		case 1: one.bytes_unchanged = false
		case 2: one.root_unchanged = false
		case 3: one.no_grant = false
		case 4: one.owner_live = false
		case 5: one.run_absent = false
		case 6: one.host_absent = false
		case 7: one.cancelled = true
		}
		g = {}
		testing.expect(t, !admit_create(&g, one))
		testing.expect(t, g.spent && g.creates == 0)
	}
}

@(test)
rendering_is_sorted_and_all_or_nothing :: proc(t: ^testing.T) {
	dst: [MAX_OUTPUT_BYTES]u8
	source := `{"z":[2,1],"a":1.50}`
	n, failure := render(.Completed, fpl.Node_Kind.Pass, 7, true, transmute([]u8)source, dst[:], context.allocator)
	testing.expect_value(t, failure, Failure.None)
	testing.expect_value(t, string(dst[:n]), "{\"output\":{\"a\":1.50,\"z\":[2,1]},\"sessionId\":\"7\",\"status\":\"completed\"}\n")
	source = `{"x":1}`
	n, _ = render(.Completed, .Literal, 1, false, transmute([]u8)source, dst[:], context.allocator)
	testing.expect_value(t, string(dst[:n]), "\"{\\\"x\\\":1}\"\n")
	n, _ = render(.Failed, .Fail, 1, false, nil, dst[:], context.allocator)
	testing.expect_value(t, string(dst[:n]), "null\n")
	n, failure = render(.Completed, .Literal, 1, false, transmute([]u8)source, dst[:4], context.allocator)
	testing.expect(t, n == 0 && failure == .Execution)
	for value in ([?]string{"42", "true", "null", "[1,2]", `{"value":42}`}) {
		n, failure = render(.Completed, .Plugin, 1, false, transmute([]u8)value, dst[:], context.allocator)
		testing.expect(t, failure == .None && n == len(value) + 1 && string(dst[:n - 1]) == value && dst[n - 1] == '\n')
	}
	for invalid in ([?]string{"", "true false", `{"x":1,"x":2}`}) {
		n, failure = render(.Completed, .Plugin, 1, false, transmute([]u8)invalid, dst[:], context.allocator)
		testing.expect(t, n == 0 && failure == .Execution)
	}
	oversized := make([]u8, MAX_OUTPUT_BYTES + 1)
	defer delete(oversized)
	n, failure = render(.Completed, .Plugin, 1, true, oversized, dst[:], context.allocator)
	testing.expect(t, n == 0 && failure == .Execution)
	// A pass never publishes bytes that are not one object.
	for text in ([?]string{"[1]", "seed", `{"a":1} x`}) {
		n, failure = render(.Completed, .Pass, 1, false, transmute([]u8)text, dst[:], context.allocator)
		testing.expect(t, n == 0 && failure == .Execution)
	}
	named_reply_values(t)
}

@(private = "file")
named_reply_values :: proc(t: ^testing.T) {
	for c in ([?]struct{kind: Reply_Value, src, want: string}{
		{.Absent, "", "null"},
		{.Text, `{"x":1}`, "\"{\\\"x\\\":1}\""},
		{.Text, " \n\r\t\b\f\x01\"\\雪😀� ", `" \n\r\t\b\f\u0001\"\\雪😀� "`},
		{.Object, " \r\n { } \t ", "{}"},
		{.Object,
			`{"雪":"雪","z":[false,null,{"y":-0,"a":1.50E+009}],"\u0061":123456789012345678901234567890,"é":true}`,
			`{"a":123456789012345678901234567890,"z":[false,null,{"a":1.50E+009,"y":-0}],"é":true,"雪":"雪"}`},
		{.Object, `{"\uD83D\uDE00":"\/","\u0000":"\u0000","\uFFFD":"\ufffd"}`,
			`{"\u0000":"\u0000","�":"�","😀":"/"}`},
	}) {
		dst: [256]u8
		n, failure := encode_reply_value(c.kind, transmute([]u8)c.src, dst[:len(c.want)], context.allocator)
		testing.expect_value(t, failure, Failure.None)
		testing.expect_value(t, n, len(c.want))
		testing.expect_value(t, string(dst[:n]), c.want)
		named_reply_refused(t, c.kind, c.src, dst[:len(c.want) - 1])
	}

	dst: [MAX_REPLY_VALUE_BYTES]u8
	named_reply_refused(t, .Invalid, "{}", dst[:])
	named_reply_refused(t, .Absent, "null", dst[:])
	named_reply_refused(t, .Absent, "", nil)
	for src in ([?]string{"", " \t\n\u3000", "a\x00b", "\xff", "\xc0\xaf", "\xed\xa0\x80"}) {
		named_reply_refused(t, .Text, src, dst[:])
	}
	for src in ([?]string{
		"", "null", "true", "42", `"text"`, "[]", "{", "{}{}", "{}\x00", "{}x",
		"{\"x\":\"\x00\"}", "{\"x\":\"\t\"}", "{\"x\":\"\xff\"}",
		`{"a":1,}`, `{"n":01}`, `{"n":1.}`, `{"n":1e+}`,
		`{"a":1,"a":2}`, `{"z":[{"a":1,"\u0061":2}]}`, `{"😀":1,"\uD83D\uDE00":2}`,
		`{"x":"\x"}`, `{"x":"\u00xz"}`, `{"x":"\ud800"}`, `{"x":"\udc00"}`, `{"x":"\ud800\u0041"}`,
	}) {
		named_reply_refused(t, .Object, src, dst[:])
	}

	for arrays in MAX_DEPTH - 1 ..= MAX_DEPTH {
		open := strings.repeat("[", arrays, context.temp_allocator)
		close := strings.repeat("]", arrays, context.temp_allocator)
		src := strings.concatenate({`{"x":`, open, close, "}"}, context.temp_allocator)
		if arrays == MAX_DEPTH {
			named_reply_refused(t, .Object, src, dst[:])
		} else {
			n, failure := encode_reply_value(.Object, transmute([]u8)src, dst[:], context.allocator)
			testing.expect_value(t, failure, Failure.None)
			testing.expect_value(t, string(dst[:n]), src)
		}
	}

	boundary: [MAX_LITERAL_BYTES + 1]u8
	for &b in boundary do b = 1
	n, failure := encode_reply_value(.Text, boundary[:MAX_LITERAL_BYTES], dst[:], context.allocator)
	testing.expect_value(t, failure, Failure.None)
	testing.expect_value(t, n, len(dst))
	want := strings.repeat(`\u0001`, MAX_LITERAL_BYTES, context.temp_allocator)
	testing.expect_value(t, string(dst[:n]), strings.concatenate({"\"", want, "\""}, context.temp_allocator))
	named_reply_refused(t, .Text, string(boundary[:MAX_LITERAL_BYTES]), dst[:len(dst) - 1])
	named_reply_refused(t, .Text, string(boundary[:]), dst[:])

	for &b in boundary do b = ' '
	boundary[0], boundary[1] = '{', '}'
	n, failure = encode_reply_value(.Object, boundary[:MAX_LITERAL_BYTES], dst[:], context.allocator)
	testing.expect_value(t, failure, Failure.None)
	testing.expect_value(t, string(dst[:n]), "{}")
	named_reply_refused(t, .Object, string(boundary[:]), dst[:])
}

@(private = "file")
named_reply_refused :: proc(t: ^testing.T, kind: Reply_Value, src: string, dst: []u8) {
	for &b in dst do b = 0xA5
	n, failure := encode_reply_value(kind, transmute([]u8)src, dst, context.allocator)
	testing.expect_value(t, n, 0)
	testing.expect_value(t, failure, Failure.Execution)
	for b in dst {
		if b != 0 {
			testing.expect(t, false, "refused reply left bytes in dst")
			break
		}
	}
}

@(private = "file")
Failing :: struct {
	inner: mem.Allocator,
	left:  int,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^Failing)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		if f.left == 0 {
			return nil, .Out_Of_Memory
		}
		f.left -= 1
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old, old_size, loc)
}

// Every allocation of decoding and admission fails in turn. The checked test
// runner reports any leak or double release.
@(test)
every_allocation_failure_is_reported_and_released :: proc(t: ^testing.T) {
	req := new(Request)
	defer free(req)
	_ = parse(.Rrun, {"pass"}, req)
	source := `{"b":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18],"a":{"c":"d"}}`
	for limit in 0 ..< 1000 {
		f := Failing{context.allocator, limit}
		a := mem.Allocator{failing_proc, &f}
		inputs: Inputs
		failure := decode_field(&inputs, .Variables, transmute([]u8)source, a)
		if failure == .None {
			p: Prepared
			p, failure = prepare(req, &inputs, a)
			prepared_destroy(&p)
		}
		inputs_destroy(&inputs)
		if failure == .None {
			testing.expect(t, limit > 0)
			plugin_allocations(t)
			named_reply_allocations(t)
			return
		}
		testing.expect_value(t, failure, Failure.Out_Of_Memory)
	}
	testing.expect(t, false, "allocation failure sweep did not finish")
}

@(private = "file")
named_reply_allocations :: proc(t: ^testing.T) {
	// The nested array grows both the node table and the member table.
	src := `{"b":[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17],"a":{"x":"雪"}}`
	want := `{"a":{"x":"雪"},"b":[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17]}`
	for limit in 0 ..< 100 {
		f := Failing{context.allocator, limit}
		dst: [128]u8
		for &b in dst do b = 0xA5
		n, failure := encode_reply_value(.Object, transmute([]u8)src, dst[:], {failing_proc, &f})
		if failure == .None {
			testing.expect(t, limit > 0)
			testing.expect_value(t, string(dst[:n]), want)
			return
		}
		testing.expect_value(t, failure, Failure.Out_Of_Memory)
		testing.expect_value(t, n, 0)
		testing.expect(t, dst == [128]u8{})
	}
	testing.expect(t, false, "named reply allocation failure sweep did not finish")
}

@(private = "file")
prepared_for :: proc(id, config, variables: string) -> (Prepared, Failure) {
	req := new(Request)
	defer free(req)
	req.id, req.has_id = id, true
	inputs: Inputs
	defer inputs_destroy(&inputs)
	if config != "" {
		if f := decode_field(&inputs, .Config, transmute([]u8)config, context.allocator); f != .None {return {}, f}
	}
	if variables != "" {
		if f := decode_field(&inputs, .Variables, transmute([]u8)variables, context.allocator); f != .None {return {}, f}
	}
	return prepare(req, &inputs, context.allocator)
}

@(test)
sleep_and_data_operations_become_a_two_step_plan :: proc(t: ^testing.T) {
	for id in ([?]string{"noko/json-compose", "noko/json-transform", "noko/array-select", "noko/array-batch"}) {
		kind, ok := builtin_of(id)
		testing.expect(t, ok && kind == .Data)
	}
	kind, ok := builtin_of("sleep")
	testing.expect(t, ok && kind == .Sleep)
	for id in ([?]string{"noko/array-gather", "data", "command", "agent", "noko/json-route",
	    "git", "noko/git-commit", "noko/git-push"}) {
		_, known := builtin_of(id)
		testing.expectf(t, !known, "accepted: %s", id)
	}

	p, f := prepared_for("noko/json-compose", `{"payload":{"a":"{{x}}"}}`, `{"x":1}`)
	testing.expect_value(t, f, Failure.None)
	defer prepared_destroy(&p)
	testing.expect_value(t, p.steps, u32(2))
	testing.expect_value(t, string(p.source), `{"format":"noko-plan-2","id":"noko-node-data","entryStepId":"input","nodes":[{"id":"input","kind":"literal","text":"{\"x\":1}"},{"id":"node","kind":"data","data":{"op":"noko/json-compose","config":{"payload":{"a":"{{x}}"}}}}],"steps":[{"id":"input","nodeId":"input"},{"id":"node","nodeId":"node"}],"transitions":[{"fromStepId":"input","target":{"kind":"local","toStepId":"node"}}]}`)

	s, sf := prepared_for("sleep", `{"durationMs":5}`, "")
	testing.expect_value(t, sf, Failure.None)
	prepared_destroy(&s)
	for bad in ([?]string{`{"durationMs":0}`, `{"durationMs":86399001}`, `{"durationMs":1.5}`, `{}`, `{"durationMs":1,"x":1}`, ""}) {
		_, got := prepared_for("sleep", bad, "")
		testing.expectf(t, got == .Invalid_Config, "%q gave %v", bad, got)
	}
	_, vars := prepared_for("sleep", `{"durationMs":5}`, `{"a":1}`)
	testing.expect_value(t, vars, Failure.Unsupported)
	_, misspelled := prepared_for("noko/json-compose", `{"paylod":{}}`, "")
	testing.expect_value(t, misspelled, Failure.Invalid_Config)
	plugin_plans(t)
}

@(private = "file")
TEST_INTEGRITY :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

@(private = "file")
plugin_allocations :: proc(t: ^testing.T) {
	req := Request{id = "demo/send", present = {.Plugins, .Authorize_Launch}}
	for limit in 0 ..= 2 {
		f := Failing{context.allocator, limit}
		a := mem.Allocator{failing_proc, &f}
		p, failure := prepare_plugin(&req, &Inputs{}, "1", TEST_INTEGRITY, 100, a)
		testing.expect_value(t, failure, Failure.None if limit == 2 else Failure.Out_Of_Memory)
		testing.expect_value(t, p.source == nil, limit < 2)
		prepared_destroy(&p)
	}
	out: [64]u8
	for limit in 0 ..< 100 {
		f := Failing{context.allocator, limit}
		n, failure := render(.Completed, .Plugin, 1, false, transmute([]u8)string(`["ok",null]`), out[:], {failing_proc, &f})
		if failure == .None {
			testing.expect_value(t, string(out[:n]), "[\"ok\",null]\n")
			return
		}
		testing.expect_value(t, failure, Failure.Out_Of_Memory)
		testing.expect_value(t, n, 0)
	}
	testing.expect(t, false, "plugin result allocation failure sweep did not finish")
}

@(private = "file")
plugin_plans :: proc(t: ^testing.T) {
	req := Request{id = "demo/send", present = {.Plugins, .Authorize_Launch}}
	// The shorter manifest cap is already measured in milliseconds.
	for base in ([2]u64{120000, 2000}) {
		for asked in ([?]u64{0, 1, 99, 100, 2000, 120000, 120001, max(u64)}) {
			inputs := Inputs{has_timeout = asked != 0, timeout_ms = asked}
			got, ok := plugin_timeout(&inputs, base)
			want := u32(min(asked, base) if asked != 0 else base)
			testing.expect(t, ok && got == want)
			p, failure := prepare_plugin(&req, &inputs, "1.0", TEST_INTEGRITY, got, context.allocator)
			defer prepared_destroy(&p)
			if !testing.expect_value(t, failure, Failure.None) {continue}
			plan, diagnostic := fpl.compile(p.source, nil, context.allocator)
			defer fpl.release(&plan)
			if !testing.expect_value(t, diagnostic.code, fpl.Code.None) {continue}
			view, found := fpl.plugin(&plan, 1)
			testing.expect(t, found && view.timeout_ms == want && !view.repeatable && view.input_as == .Json)
			testing.expect(t, view.id == req.id && view.version == "1.0" && view.integrity == TEST_INTEGRITY)
		}
	}
	inputs: Inputs
	defer inputs_destroy(&inputs)
	testing.expect_value(t, decode_field(&inputs, .Sandbox_Options, transmute([]u8)string(`{"timeoutMs":18446744073709551615}`), context.allocator), Failure.None)
	testing.expect_value(t, inputs.timeout_ms, max(u64))
}
