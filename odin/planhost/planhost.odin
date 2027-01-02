package planhost

// Headless admission owner (design.md "Composition and lifetime" 1).
// Imports only core and flowplan: no file, process, service or provider
// effect lives here. Callers own the returned plan and must fp.release it.

import "core:mem"
import fp "../flowplan"

// The one trusted local profile used by every file surface: Compute and
// Assistant roles, no external dependencies. `agent` is the only variable
// bit; read surfaces pass --check-agent, run passes the validated grant bit.
local_caps :: proc(check_agent: bool) -> fp.Capabilities {
	return {roles = {.Compute, .Assistant}, agent = check_agent}
}

// The durable run and `validate`, which launches nothing, also admit command
// steps and the gated kinds. The bundle definition profile admits commands
// for inspection only. Sleep and data steps need no launch consent.
run_caps :: proc(agent, command: bool, workflow := false) -> fp.Capabilities {
	caps := local_caps(agent)
	caps.command = command
	caps.kinds += {.Sleep}
	caps.kinds += {.Data}
	caps.kinds += {.Container, .Records, .Git, .Plugin}
	if workflow {caps.kinds += {.Workflow}}
	caps.dynamic_items = true
	return caps
}

// Definition-only profile. It admits Compute, Assistant and Reviewer roles and
// agent syntax so a catalog may describe, validate and store a definition. It
// carries no executable, driver or grant, so it can never start work. Launch
// authority stays with the runtime profile and its validated grant.
definition_caps :: proc() -> fp.Capabilities {
	return {roles = {.Compute, .Assistant, .Reviewer}, agent = true, kinds = {.Native}}
}

validation_caps :: proc(agent: bool) -> fp.Capabilities {
	caps := run_caps(agent, agent, true)
	caps.kinds += {.Native}
	return caps
}

stored_native_caps :: proc() -> fp.Capabilities {
	return {roles = {.Compute}, kinds = {.Native}}
}

// Definition-only admission for validated bundle projections.
bundle_definition_caps :: proc() -> fp.Capabilities {
	caps := definition_caps()
	caps.command = true
	return caps
}

// Execution profile of the guarded review-run route. Only that route adds
// Reviewer to the local roles. The caller still supplies the launch grant.
review_caps :: proc() -> fp.Capabilities {
	return {roles = {.Compute, .Assistant, .Reviewer}, agent = true}
}

// Compile once, then admit once, in that order. On denial the compiled
// owner is released here and a zero plan is returned, so no caller can
// dispatch from a denied handle. On success the sole owner moves to the
// caller, who defers fp.release.
open :: proc(source: []u8, bindings: []fp.Binding, caps: fp.Capabilities, a: mem.Allocator) -> (fp.Plan, fp.Diagnostic) {
	return open_in_mode(source, bindings, caps, a, false)
}

// Explicit opt-in for the checked window form. Identical to open for every
// source without a window declaration. Only a caller that can execute a
// window may use it. The sole owner moves to the caller as with open.
open_checked :: proc(source: []u8, bindings: []fp.Binding, caps: fp.Capabilities, a: mem.Allocator) -> (fp.Plan, fp.Diagnostic) {
	return open_in_mode(source, bindings, caps, a, true)
}

// The watch binding opts into authored agent step deadlines. Capabilities and
// ownership follow the same admission path as open and open_checked.
open_watched :: proc(source: []u8, caps: fp.Capabilities, window: bool, a: mem.Allocator) -> (fp.Plan, fp.Diagnostic) {
	return open_in_mode(source, nil, caps, a, window, watched = true)
}

@(private)
open_in_mode :: proc(source: []u8, bindings: []fp.Binding, caps: fp.Capabilities, a: mem.Allocator, checked: bool, watched := false) -> (fp.Plan, fp.Diagnostic) {
	plan: fp.Plan
	d: fp.Diagnostic
	if watched {
		plan, d = fp.compile_watched(source, checked, a)
	} else if checked {
		plan, d = fp.compile_checked(source, bindings, a)
	} else {
		plan, d = fp.compile(source, bindings, a)
	}
	if d.code != .None {
		return nil, d
	}
	if d = fp.admit(&plan, caps); d.code != .None {
		fp.release(&plan)
		return nil, d
	}
	return plan, {}
}

// All-or-nothing diagnostic formatting over exactly fp.format_diagnostic
// bytes. A zero diagnostic formats to zero bytes.
describe :: proc(d: fp.Diagnostic, dst: []u8) -> (int, bool) {
	if d.code == .None {
		return 0, true
	}
	return fp.format_diagnostic(d, dst)
}

// The static-reporting codes of design.md rule 1: Out_Of_Memory or
// Internal in any phase. These are reported as fixed literals by callers
// without calling describe.
static_code :: proc "contextless" (d: fp.Diagnostic) -> (code: fp.Code, ok: bool) {
	if d.code == .Out_Of_Memory || d.code == .Internal {
		return d.code, true
	}
	return .None, false
}

// Synthesized Syntax Limit at source offset zero, identical to the
// oversize-source diagnostic fp.compile returns for >1MiB input.
limit_diagnostic :: proc "contextless" () -> fp.Diagnostic {
	return {code = .Limit, phase = .Syntax}
}

// Write the 64 lowercase hex digits of a digest into out (exactly 64
// bytes). Returns false without writing when out is too short.
hex32 :: proc(out: []u8, v: [32]u8) -> bool {
	if len(out) < 64 {
		return false
	}
	digits := "0123456789abcdef"
	for i in 0 ..< 32 {
		out[i * 2] = digits[v[i] >> 4]
		out[i * 2 + 1] = digits[v[i] & 15]
	}
	return true
}
