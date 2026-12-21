package planhost

// Shared bounded typed inputs. Everything here is borrowed for one operation.
// Strings are never copied, retained or logged. The caller keeps argv or
// decoded request storage alive until the plan is released or the call returns.

import "core:mem"
import fp "../flowplan"

MAX_INPUT_BINDINGS :: 64
MAX_INPUT_DEPENDENCIES :: 64
MAX_INPUT_BYTES :: 270336

// Explicit parameter values and the dependency permissions asserted by the
// caller. The zero value is the exact empty input.
Inputs :: struct {
	bindings: []fp.Binding,
	dependencies: []string,
}

Input_Error :: enum u8 {None, Binding_Count, Dependency_Count, Byte_Limit}

// Fixed storage that collects pairs and permissions in input order, so a
// parser needs no unbounded packing. Capacity is checked before each store.
Input_Set :: struct {
	pairs: [MAX_INPUT_BINDINGS]fp.Binding,
	dependencies: [MAX_INPUT_DEPENDENCIES]string,
	n_pairs, n_dependencies, bytes: int,
}

input_add_binding :: proc(s: ^Input_Set, name, value: string) -> Input_Error {
	if s.n_pairs >= MAX_INPUT_BINDINGS {return .Binding_Count}
	if len(name) > MAX_INPUT_BYTES-s.bytes || len(value) > MAX_INPUT_BYTES-s.bytes-len(name) {return .Byte_Limit}
	s.pairs[s.n_pairs] = {name, value}
	s.n_pairs += 1
	s.bytes += len(name)+len(value)
	return .None
}

input_add_dependency :: proc(s: ^Input_Set, id: string) -> Input_Error {
	if s.n_dependencies >= MAX_INPUT_DEPENDENCIES {return .Dependency_Count}
	s.dependencies[s.n_dependencies] = id
	s.n_dependencies += 1
	return .None
}

// The view borrows the set, which must stay in place while the view is used.
input_view :: proc(s: ^Input_Set) -> Inputs {
	return {bindings = s.pairs[:s.n_pairs], dependencies = s.dependencies[:s.n_dependencies]}
}

// Count and capacity check only. Names, text and IDs keep flowplan's own
// diagnostics and order, so nothing is validated twice here.
check_inputs :: proc "contextless" (in_: Inputs) -> Input_Error {
	if len(in_.bindings) > MAX_INPUT_BINDINGS {return .Binding_Count}
	if len(in_.dependencies) > MAX_INPUT_DEPENDENCIES {return .Dependency_Count}
	total := 0
	for b in in_.bindings {
		if len(b.name) > MAX_INPUT_BYTES-total {return .Byte_Limit}
		total += len(b.name)
		if len(b.value) > MAX_INPUT_BYTES-total {return .Byte_Limit}
		total += len(b.value)
	}
	return .None
}

inputs_empty :: proc "contextless" (in_: Inputs) -> bool {
	return len(in_.bindings) == 0 && len(in_.dependencies) == 0
}

// Diagnostic for an input that fails check_inputs, matching what flowplan
// reports for the same overflow.
input_diagnostic :: proc "contextless" (e: Input_Error) -> fp.Diagnostic {
	switch e {
	case .None: return {}
	case .Binding_Count: return {code = .Count_Limit, phase = .Resolution, at = {root = .Bindings}}
	case .Dependency_Count: return {code = .Count_Limit, phase = .Admission, at = {root = .Caps}}
	case .Byte_Limit: return {code = .Limit, phase = .Resolution, at = {root = .Bindings}}
	}
	return {code = .Internal}
}

// True when a diagnostic comes from the caller's bindings or permissions and
// says nothing about the stored source.
caller_diagnostic :: proc "contextless" (d: fp.Diagnostic) -> bool {
	#partial switch d.code {
	case .Duplicate_Binding, .Unknown_Binding, .Missing_Binding, .Missing_Parameter, .Denied: return true
	}
	return d.at.root == .Bindings || d.at.root == .Caps
}

// The execution profile for a run. Permissions come only from the request.
runtime_caps :: proc(check_agent: bool, in_: Inputs) -> fp.Capabilities {
	caps := local_caps(check_agent)
	caps.dependencies = in_.dependencies
	return caps
}

// Operator ceiling for serve. Each request subset is checked against it.
within_ceiling :: proc(in_: Inputs, ceiling: []string) -> fp.Diagnostic {
	return fp.unapproved_dependency(in_.dependencies, ceiling)
}

// Compile with the bindings, admit with exactly the supplied permissions, then
// reject any permission no effective requirement uses, in input order. Any
// denial releases the plan here and returns a zero plan. caps.dependencies is
// replaced by in_.dependencies, so a profile never carries ambient permissions.
open_inputs :: proc(source: []u8, in_: Inputs, caps: fp.Capabilities, a: mem.Allocator) -> (fp.Plan, fp.Diagnostic) {
	if e := check_inputs(in_); e != .None {return nil, input_diagnostic(e)}
	effective := caps
	effective.dependencies = in_.dependencies
	plan, d := open(source, in_.bindings, effective, a)
	if d.code != .None {return nil, d}
	if d = fp.unrequired_dependency(&plan, in_.dependencies); d.code != .None {
		fp.release(&plan)
		return nil, d
	}
	return plan, {}
}

// Admission for a plan that is already compiled, such as a selection. The
// caller keeps ownership and releases it on denial.
admit_inputs :: proc(plan: ^fp.Plan, in_: Inputs, caps: fp.Capabilities) -> fp.Diagnostic {
	effective := caps
	effective.dependencies = in_.dependencies
	if d := fp.admit(plan, effective); d.code != .None {return d}
	return fp.unrequired_dependency(plan, in_.dependencies)
}
