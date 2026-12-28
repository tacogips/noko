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

// A bundle projection can be inspected but must never be used for execution.
@(private)
compile_bundle_candidate :: proc(id: string, source, body: []u8, inputs: host.Inputs, a: mem.Allocator) -> (fp.Plan, fp.Diagnostic, Error) {
 entries: [BUNDLE_MAX_ENTRIES]Bundle_Entry
 n, root, ok := parse_bundle(body,&entries)
 if !ok || bundle_cost(id,source,body) > MAX_ITEM_BYTES || string(entries[root].bytes) != string(source) { return nil, {}, .Invalid_Input }
 assets: [BUNDLE_MAX_ENTRIES]fp.Bundle_Asset
 for entry, index in entries[:n] {
  assets[index] = {path = entry.path, directory = entry.kind == .Directory, executable = entry.executable, bytes = entry.bytes}
 }
 projected, err := fp.resolve_bundle(source,assets[:n],a)
 if err == .Out_Of_Memory { return nil, {code = .Out_Of_Memory}, .Out_Of_Memory }
 if err != .None { return nil, {}, .Invalid_Input }
 defer { mem.zero_slice(projected[:]); delete(projected) }
 return compile_candidate_inputs(id,projected[:],inputs,host.bundle_definition_caps(),a)
}

@(private)
compile_content :: proc(id: string, source, body: []u8, inputs: host.Inputs, a: mem.Allocator) -> (fp.Plan, fp.Diagnostic, Error) {
 if body != nil { return compile_bundle_candidate(id,source,body,inputs,a) }
 return compile_candidate_inputs(id,source,inputs,candidate_caps(),a)
}

@(private)
content_digests :: proc(summary: fp.Summary, body: []u8) -> (revision, instance: Digest) {
 if body == nil { return summary.revision, summary.instance }
 revision = bundle_hash(body)
 return revision, bundle_instance(revision,summary.instance)
}
