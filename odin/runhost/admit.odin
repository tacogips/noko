package runhost

// Single shared admission point for durable file plans. Create, hydration
// and model lookup all call admit_source once per snapshot. It runs
// planhost.open (compile then admit), refuses unsupported deployment
// semantics and then borrows the mechanical scheduler view from
// flowplan/local. No second parser or compiler lives here.

import fpl "../flowplan"
import fr "../flowrun"
import local "../flowplan/local"
import ph "../planhost"
import "core:mem"

@(private)
Admitted :: struct {
	handle: fpl.Plan,
	owner:  local.Owner,
	has:    bool,
	revision, instance: [32]u8,
	max_issues: u32,
}

@(private)
admit_code_text :: proc(c: fpl.Code) -> string {
	#partial switch c {
	case .Out_Of_Memory: return "out_of_memory"
	case .Internal: return "internal"
	case .Denied: return "denied"
	case .Invalid_Json: return "invalid_json"
	case .Limit: return "limit"
	case .Unsupported: return "invalid_plan"
	}
	return "invalid_plan"
}

// Checked front-end compile and admission for the durable window mode, with no
// bindings. The diagnostic is returned unchanged. The caller owns a successful
// plan.
@(private)
admit_checked_plan :: proc(source: []u8, agent_cap: bool, a: mem.Allocator) -> (fpl.Plan, fpl.Diagnostic) {
	return ph.open_checked(source, nil, ph.local_caps(agent_cap), a)
}

// agent is the validated consent bit. Reopen passes true because launch
// authority is checked separately against the sealed grant or manifest.
@(private)
admit_source :: proc(source: []u8, agent: bool, a: mem.Allocator, command := false, workflow := false) -> (ad: Admitted, code: string) {
	// A run with calls is versioned, so a reopen that passes command admits it.
	caps := ph.run_caps(agent, command, command || workflow)
	handle, d := ph.open(source, nil, caps, a)
	if d.code != .None {
		return {}, admit_code_text(d.code)
	}
	return admit_finish(handle, caps, a)
}

// Same admission with explicit parameter values and dependency permissions.
// Permissions come only from the inputs, and a permission no requirement uses
// is refused. Codes never carry a name or a value.
@(private)
admit_source_inputs :: proc(source: []u8, in_: ph.Inputs, agent: bool, a: mem.Allocator) -> (ad: Admitted, code: string) {
	handle, d := ph.open_inputs(source, in_, ph.local_caps(agent), a)
	if d.code != .None {
		return {}, admit_input_code_text(d)
	}
	return admit_finish(handle, ph.runtime_caps(agent, in_), a)
}

@(private)
admit_input_code_text :: proc(d: fpl.Diagnostic) -> string {
	if !ph.caller_diagnostic(d) {
		return admit_code_text(d.code)
	}
	#partial switch d.code {
	case .Denied: return "denied"
	case .Limit, .Count_Limit: return "limit"
	case .Out_Of_Memory: return "out_of_memory"
	case .Internal: return "internal"
	}
	return "invalid_input"
}

// Takes the compiled and admitted handle. On any refusal it is released here.
@(private)
admit_finish :: proc(handle: fpl.Plan, caps: fpl.Capabilities, a: mem.Allocator) -> (ad: Admitted, code: string) {
	handle := handle
	sum, ok := fpl.summary(&handle)
	if !ok {
		fpl.release(&handle)
		return {}, "internal"
	}
	// Advisory recovery has no recorded durable disposition yet. Refuse it
	// before any effect rather than treating failure as success.
	for i in 0 ..< sum.steps {
		sv, found := fpl.step(&handle, fpl.Step_Index(i))
		if !found {
			fpl.release(&handle)
			return {}, "internal"
		}
		if sv.advisory_size != 0 {
			fpl.release(&handle)
			return {}, "unsupported"
		}
	}
	owner, c := local.open_owner(&handle, caps, a)
	if c != .None {
		fpl.release(&handle)
		return {}, admit_code_text(c)
	}
	ad = {handle = handle, owner = owner, has = true, revision = sum.revision, instance = sum.instance, max_issues = sum.max_issues}
	return ad, ""
}

@(private)
admitted_plan :: proc(ad: ^Admitted) -> ^fr.Plan {
	return local.owner_plan(&ad.owner)
}

// True when the compiled plan ID equals id.
@(private)
admitted_id_is :: proc(ad: ^Admitted, id: string) -> bool {
	if !ad.has {
		return false
	}
	sum, ok := fpl.summary(&ad.handle)
	return ok && sum.id == id
}

@(private)
admitted_release :: proc(ad: ^Admitted) {
	if !ad.has {return}
	local.release_owner(&ad.owner)
	fpl.release(&ad.handle)
	ad^ = {}
}
