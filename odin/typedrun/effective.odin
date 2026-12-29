package typedrun

// Evidence from one authorized probe. Missing means that the host measured
// no exact local binding for the supplied control.
Control_Evidence :: enum u8 { Omitted, Invalid, Missing, Different, Matches }

Execute_Control :: enum u8 { Variables, Node_Patch, Concurrency, Loop, Disable_Guard, Step_Timeout }

Execute_Measurement :: struct {
	legacy: Execute_Facts,
	controls: [Execute_Control]Control_Evidence,
	values: [Execute_Control][32]u8, // measured JSON trees, including explicit {}
}

// The legacy facts retain the same precedence. Only nonempty object facts
// backed by a positive measurement are discharged.
decide_effective_execute :: proc "contextless" (m: Execute_Measurement) -> Refusal {
	f := m.legacy
	different := false
	for evidence in m.controls {
		switch evidence {
		case .Omitted, .Matches:
		case .Invalid: f.bad_object = true
		case .Missing: f.unbound = true
		case .Different: different = true
		}
	}
	if m.controls[.Variables] == .Matches || m.controls[.Variables] == .Different {
		if !object_bad(f.runtime_variables) {f.runtime_variables = {}}
	}
	if m.controls[.Node_Patch] == .Matches || m.controls[.Node_Patch] == .Different {
		if !object_bad(f.node_patch) {f.node_patch = {}}
	}
	refusal := decide_execute(f)
	if refusal == .None && different {return .Resolver}
	return refusal
}
