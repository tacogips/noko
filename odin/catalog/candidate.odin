package catalog

import "core:mem"
import fp "../flowplan"
import host "../planhost"

// The returned plan owns its decoded data. The caller releases it with
// flowplan.release; source and bindings remain borrowed only during this call.
// This variant takes the exact empty input.
compile_candidate :: proc(id: string, source: []u8, caps: fp.Capabilities, a: mem.Allocator) -> (fp.Plan, fp.Diagnostic, Error) {
 return compile_candidate_inputs(id, source, {}, caps, a)
}

// Compile and admit with explicit typed inputs. The permissions in inputs
// replace any in caps, so no profile carries an ambient grant. On failure the
// plan is a zero value and the diagnostic uses flowplan's order and locations.
compile_candidate_inputs :: proc(id: string, source: []u8, inputs: host.Inputs, caps: fp.Capabilities, a: mem.Allocator) -> (fp.Plan, fp.Diagnostic, Error) {
 if !valid_id(id) || len(source) > default_limits().max_item_bytes { return nil, {}, .Invalid_Input }
 plan, diagnostic := host.open_inputs(source, inputs, caps, a)
 if diagnostic.code != .None { return nil, diagnostic, .Invalid_Input }
 summary, ok := fp.summary(&plan)
 if !ok || summary.id != id {
  fp.release(&plan)
  return nil, {}, .Invalid_Input
 }
 // A catalog definition cannot keep a response lifetime. Candidate, restore,
 // stored inspection and selection all pass here.
 if _, status := fp.question(&plan); status != .Absent {
  fp.release(&plan)
  return nil, {code = .Unsupported, phase = .Admission}, .Unsupported
 }
 view: host.View
 diagnostic = host.project(&plan, &view)
 if diagnostic.code != .None {
  fp.release(&plan)
  return nil, diagnostic, .Invalid_Input
 }
 return plan, {}, .None
}

@(private)
candidate_caps :: proc() -> fp.Capabilities {
 // Registration admission only. It ignores launch grants and the environment,
 // so agent and reviewer definitions can be stored. Run re-admits separately.
 return host.definition_caps()
}
