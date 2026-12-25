#+test
package planhost

import "core:testing"
import fp "../flowplan"

@(private="file")
SOURCE :: `{"format":"noko-plan-1","id":"w","entryStepId":"s","requires":["db"],"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"parameters":[{"name":"p","type":"text"}]}`

@(test)
inputs_open_binds_and_authorizes :: proc(t: ^testing.T) {
	// Typed local example. One text value and one permission, both borrowed.
	set: Input_Set
	testing.expect_value(t, input_add_binding(&set, "p", "a=b é"), Input_Error.None)
	testing.expect_value(t, input_add_dependency(&set, "db"), Input_Error.None)
	in_ := input_view(&set)
	plan, d := open_inputs(transmute([]u8)string(SOURCE), in_, definition_caps(), context.allocator)
	testing.expect_value(t, d.code, fp.Code.None)
	if plan == nil {return}
	first, _ := fp.summary(&plan)
	fp.release(&plan)

	// The same effective value gives the same instance. Other values differ.
	same := Inputs{bindings = []fp.Binding{{"p", "a=b é"}}, dependencies = []string{"db"}}
	plan, d = open_inputs(transmute([]u8)string(SOURCE), same, definition_caps(), context.allocator)
	testing.expect_value(t, d.code, fp.Code.None)
	again, _ := fp.summary(&plan)
	fp.release(&plan)
	testing.expect(t, again.instance == first.instance && again.revision == first.revision)
	other := Inputs{bindings = []fp.Binding{{"p", "other"}}, dependencies = []string{"db"}}
	plan, d = open_inputs(transmute([]u8)string(SOURCE), other, definition_caps(), context.allocator)
	changed, _ := fp.summary(&plan)
	fp.release(&plan)
	testing.expect(t, changed.revision == first.revision && changed.instance != first.instance)
}

@(test)
inputs_open_refusals_return_no_plan :: proc(t: ^testing.T) {
	src := transmute([]u8)string(SOURCE)
	bind := []fp.Binding{{"p", "v"}}
	cases := [?]struct {in_: Inputs, code: fp.Code, denial: fp.Denial}{
		{{}, .Missing_Binding, .None},
		{{bindings = bind}, .Denied, .Dependency},
		{{bindings = bind, dependencies = []string{"db", "extra"}}, .Denied, .Dependency},
		{{bindings = bind, dependencies = []string{"db", "db"}}, .Duplicate_Id, .None},
		{{bindings = []fp.Binding{{"q", "v"}}, dependencies = []string{"db"}}, .Unknown_Binding, .None},
		{{bindings = []fp.Binding{{"p", "v"}, {"p", "w"}}, dependencies = []string{"db"}}, .Duplicate_Binding, .None},
		{{bindings = []fp.Binding{{"p", ""}}, dependencies = []string{"db"}}, .Invalid_Text, .None},
	}
	for c in cases {
		plan, d := open_inputs(src, c.in_, definition_caps(), context.allocator)
		testing.expect(t, plan == nil)
		testing.expect_value(t, d.code, c.code)
		testing.expect_value(t, d.denial, c.denial)
	}
	// The surplus diagnostic points at the offending input index.
	_, d := open_inputs(src, {bindings = bind, dependencies = []string{"db", "extra"}}, definition_caps(), context.allocator)
	testing.expect(t, d.at.root == .Caps && d.at.count == 2 && d.at.segments[1].index == 1)
}

@(test)
inputs_profiles_never_carry_permissions :: proc(t: ^testing.T) {
	// A profile with ambient permissions cannot widen the request.
	ambient := definition_caps()
	ambient.dependencies = []string{"db"}
	_, d := open_inputs(transmute([]u8)string(SOURCE), {bindings = []fp.Binding{{"p", "v"}}}, ambient, context.allocator)
	testing.expect_value(t, d.denial, fp.Denial.Dependency)
	caps := runtime_caps(false, {dependencies = []string{"db"}})
	testing.expect(t, !caps.agent && len(caps.dependencies) == 1 && .Reviewer not_in caps.roles)
	testing.expect(t, within_ceiling({dependencies = []string{"db"}}, []string{"db", "cache"}).code == .None)
	testing.expect_value(t, within_ceiling({dependencies = []string{"db", "x"}}, []string{"db"}).code, fp.Code.Denied)
}

@(test)
inputs_bounds_are_checked_before_copying :: proc(t: ^testing.T) {
	set: Input_Set
	for i in 0 ..< MAX_INPUT_BINDINGS {
		testing.expect_value(t, input_add_binding(&set, "n", "v"), Input_Error.None)
		_ = i
	}
	testing.expect_value(t, input_add_binding(&set, "n", "v"), Input_Error.Binding_Count)
	for _ in 0 ..< MAX_INPUT_DEPENDENCIES {
		testing.expect_value(t, input_add_dependency(&set, "d"), Input_Error.None)
	}
	testing.expect_value(t, input_add_dependency(&set, "d"), Input_Error.Dependency_Count)
	testing.expect_value(t, check_inputs(input_view(&set)), Input_Error.None)

	// Total name and value bytes stop at exactly the limit.
	big: Input_Set
	name := string(make([]u8, 1000, context.temp_allocator))
	value := string(make([]u8, MAX_INPUT_BYTES-1000, context.temp_allocator))
	testing.expect_value(t, input_add_binding(&big, name, value), Input_Error.None)
	testing.expect_value(t, input_add_binding(&big, "n", ""), Input_Error.Byte_Limit)
	over := Inputs{bindings = []fp.Binding{{name, value}, {"n", ""}}}
	testing.expect_value(t, check_inputs(over), Input_Error.Byte_Limit)
	_, d := open_inputs(transmute([]u8)string(SOURCE), over, definition_caps(), context.allocator)
	testing.expect_value(t, d.code, fp.Code.Limit)
	testing.expect(t, inputs_empty({}))
}
