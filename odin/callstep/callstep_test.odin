#+test
package callstep

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import ci "../callinputs"
import "decide"

@(private = "file")
BASE := [?]string {
	"demo", "b", "--expected", "00000000000000000000000000000001/demo/1", "--store", "/private/r",
	"--run-id=7", "--timeout-ms", "5000", "--max-steps", "9",
}

@(private = "file")
parsed :: proc(extra: ..string) -> (Options, Usage_Error) {
	args: [32]string
	n := copy(args[:], BASE[:])
	n += copy(args[n:], extra)
	return parse(args[:n])
}

@(test)
grammar_accepts_only_the_exact_form :: proc(t: ^testing.T) {
	o, e := parsed()
	testing.expect_value(t, e.code, Usage_Code.None)
	testing.expect_value(t, o.workflow, "demo")
	testing.expect_value(t, o.step, "b")
	testing.expect_value(t, o.run_id, u64(7))
	testing.expect_value(t, o.max_steps, u32(9))
	o, e = parsed("--allow-dependency", "a", "--allow-dependency=b")
	testing.expect_value(t, o.n_dependencies, 2)
	many := make([dynamic]string, context.temp_allocator)
	append(&many, ..BASE[:])
	for i in 0 ..< MAX_DEPENDENCIES {append(&many, "--allow-dependency", fmt.tprintf("d%d", i))}
	o, e = parse(many[:])
	testing.expect(t, e.code == .None && o.n_dependencies == MAX_DEPENDENCIES)
	append(&many, "--allow-dependency", "over")
	_, e = parse(many[:])
	testing.expect_value(t, e.code, Usage_Code.Out_Of_Range)
	help := []string{"--help"}
	o, e = parse(help)
	testing.expect(t, o.help && e.code == .None)

	cases := [][]string {
		{"extra"}, {"-x"}, {"--"}, {"--help"}, {"--unknown", "1"}, {"--variables="}, {"--variables"},
		{"--variables", "{}", "--variables", "{}"}, {"--allow-dependency", "a", "--allow-dependency", "a"},
		{"--authorize-launch=1"}, {""},
	}
	for extra in cases {
		_, bad := parsed(..extra)
		testing.expectf(t, bad.code != .None, "accepted %v", extra)
	}
}

@(test)
refusals_keep_their_precedence :: proc(t: ^testing.T) {
	for name in ([]string{"--supervisor-mode", "--supervisor-mode=1", "--session-store=/x", "--output=json", "--env"}) {
		_, e := parsed(name)
		testing.expect_value(t, e.code, Usage_Code.Unsupported)
	}
	_, e := parsed("--message-json", "1", "--message-file", "f", "--mock-scenario", "m")
	testing.expect_value(t, e.code, Usage_Code.Conflict)
	for option in ([?]Option{.Resume_Step_Exec, .Continue_Session, .Mock_Scenario, .Prompt_Variant}) {
		flag := fmt.tprintf("--%s", OPTION_NAMES[option])
		argv: [32]string
		n := copy(argv[:], BASE[:])
		argv[n], argv[n+1] = flag, "x"
		o, accepted := parse(argv[:n+2])
		testing.expect(t, accepted.code == .None && o.values[option] == "x")
		_, e = parse(argv[:n+1])
		testing.expect_value(t, e.code, Usage_Code.Missing_Value)
		_, e = parsed("--save-conversation", flag, "x")
		testing.expect_value(t, e.code, Usage_Code.None if option == .Prompt_Variant else .Conflict)
		if option == .Resume_Step_Exec || option == .Continue_Session {
			_, e = parsed("--mock-scenario", "m", flag, "x")
			testing.expect_value(t, e.code, Usage_Code.Conflict)
		}
	}
	o, accepted := parsed("--resume-step-exec=call-1-0-1", "--continue-session=1", "--prompt-variant=name")
	testing.expect(t, accepted.code == .None && o.values[.Continue_Session] == "1" &&
		o.values[.Resume_Step_Exec] == "call-1-0-1" && o.values[.Prompt_Variant] == "name")
	for partial in ([][]string{{"--authorize-launch"}, {"--claude", "/c"}, {"--authorize-launch", "--claude", "/c", "--home", "/h"}}) {
		_, e = parsed(..partial)
		testing.expect_value(t, e.code, Usage_Code.Partial_Grant)
	}
}

@(test)
budgets_are_checked_before_conversion :: proc(t: ^testing.T) {
	one :: proc(name, value: string) -> Usage_Code {
		args := []string {
			"w", "s", "--expected", "e", "--store", "/r",
			"--run-id", value if name == "run" else "1",
			"--timeout-ms", value if name == "timeout" else "1",
			"--max-steps", value if name == "steps" else "1",
		}
		_, e := parse(args)
		return e.code
	}
	testing.expect_value(t, one("timeout", "86399000"), Usage_Code.None)
	testing.expect_value(t, one("timeout", "+5"), Usage_Code.None)
	testing.expect_value(t, one("steps", "256"), Usage_Code.None)
	testing.expect_value(t, one("run", "9223372036854775807"), Usage_Code.None)
	for bad in ([][2]string {
		{"timeout", "0"}, {"timeout", "86399001"}, {"timeout", "2147483648"}, {"timeout", "-1"}, {"timeout", "1.5"},
		{"steps", "0"}, {"steps", "257"}, {"steps", "4294967297"}, {"run", "0"}, {"run", "9223372036854775808"},
	}) {
		testing.expectf(t, one(bad[0], bad[1]) == .Out_Of_Range, "accepted %v", bad)
	}
}

@(private = "file")
convert :: proc(variables, message: string) -> (^Inputs, Input_Error) {
	return prepare_inputs(transmute([]u8)variables, variables != "", transmute([]u8)message, message != "", context.allocator)
}

@(test)
messages_keep_type_and_canonical_order :: proc(t: ^testing.T) {
	cases := [][3]string {
		{"", "", ""},
		{`{"message":"a\n\u00e9"}`, "", "a\né"},
		{`{"message":"old"}`, `"new"`, "new"},
		{"", `{"b":[1,true,null],"a":"{\"x\":1}"}`, `{"a":"{\"x\":1}","b":[1,true,null]}`},
		{"", "null", "null"},
		{"", "2.50", "2.50"},
	}
	for c in cases {
		in_, e := convert(c[0], c[1])
		testing.expect_value(t, e, Input_Error.None)
		if in_ != nil {
			testing.expect_value(t, incoming(in_), c[2])
			release_inputs(in_)
		}
	}
}

@(test)
malformed_and_excessive_inputs_are_refused :: proc(t: ^testing.T) {
	refused :: proc(t: ^testing.T, variables, message: string, want: Input_Error) {
		in_, e := convert(variables, message)
		testing.expectf(t, e == want && in_ == nil, "%q %q gave %v", variables, message, e)
		release_inputs(in_)
	}
	refused(t, `[]`, "", .Not_Object)
	refused(t, `{"a":1}`, "", .Non_Text_Binding)
	refused(t, `{"a":"1","\u0061":"2"}`, "", .Duplicate_Key)
	refused(t, "", `{"x":{"k":1,"k":2}}`, .Duplicate_Key)
	refused(t, "", `{} {}`, .Invalid_Json)
	refused(t, "", `"\u0000"`, .Invalid_Json)
	refused(t, "", `"\ud800"`, .Invalid_Json)
	refused(t, "", "\"\xff\"", .Invalid_Json)
	refused(t, "", `01`, .Invalid_Json)
	refused(t, "", `9007199254740992`, .Number)
	refused(t, "", `0.1234567890123456`, .Number)
	refused(t, "", `1e301`, .Number)

	deep: [2 * (ci.MAX_DEPTH + 1)]u8
	for i in 0 ..< ci.MAX_DEPTH + 1 {deep[i], deep[len(deep) - 1 - i] = '[', ']'}
	refused(t, "", string(deep[:]), .Depth)

	long := make([]u8, MAX_INCOMING + 3, context.temp_allocator)
	mem.set(raw_data(long), 'a', len(long))
	long[0], long[MAX_INCOMING + 1] = '"', '"'
	exact, e := convert("", string(long[:MAX_INCOMING + 2]))
	testing.expect_value(t, e, Input_Error.None)
	release_inputs(exact)
	long[MAX_INCOMING + 1], long[MAX_INCOMING + 2] = 'a', '"'
	refused(t, "", string(long), .Incoming_Limit)
	huge := make([]u8, MAX_RAW_BYTES + 1, context.temp_allocator)
	refused(t, "", string(huge), .Too_Large)
	// The raw limit covers both documents together.
	refused(t, "{}", string(huge[:MAX_RAW_BYTES - 1]), .Too_Large)

	members :: proc(n: int) -> string {
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '{')
		for i in 0 ..< n {
			if i > 0 {strings.write_byte(&b, ',')}
			fmt.sbprintf(&b, `"k%d":"v"`, i)
		}
		strings.write_byte(&b, '}')
		return strings.to_string(b)
	}
	full, full_error := convert(members(MAX_BINDINGS), "")
	testing.expect_value(t, full_error, Input_Error.None)
	release_inputs(full)
	refused(t, members(MAX_BINDINGS + 1), "", .Binding_Count)
}

@(test)
fingerprint_ignores_order_and_keeps_type :: proc(t: ^testing.T) {
	print :: proc(variables, message: string, dependencies: []string) -> [32]u8 {
		in_, _ := convert(variables, message)
		defer release_inputs(in_)
		return fingerprint(in_, dependencies)
	}
	ab := []string{"a", "b"}
	ba := []string{"b", "a"}
	testing.expect(t, print(`{"x":"1","y":"2"}`, "", ab) == print(`{"y":"2","x":"1"}`, "", ba))
	testing.expect(t, print(`{"x":"1"}`, "", nil) != print(`{"x":"2"}`, "", nil))
	testing.expect(t, print("", `"1"`, nil) != print("", `1`, nil))
	testing.expect(t, print("", `""`, nil) != print("", "", nil))
}

@(test)
report_is_one_sorted_line :: proc(t: ^testing.T) {
	text := `{"a":1}`
	line, ok := report_line(7, decide.Status.Completed, true, transmute([]u8)text, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, string(line), "{\"output\":\"{\\\"a\\\":1}\",\"sessionId\":\"7\",\"status\":\"completed\"}\n")
	delete(line)
	line, ok = report_line(8, .Failed, false, nil, context.allocator)
	testing.expect_value(t, string(line), "{\"output\":null,\"sessionId\":\"8\",\"status\":\"failed\"}\n")
	delete(line)
}
