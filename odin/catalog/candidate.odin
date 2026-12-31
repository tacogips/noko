package catalog

import "core:crypto/sha2"
import "core:mem"
import fp "../flowplan"
import host "../planhost"
import task "../taskcommand"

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

// Kind describes catalog content. It is never an execution grant.
Content_Kind :: enum u8 {Invalid, Plan, Inbound_Worker}

@(private)
Compiled_Definition :: struct {
 kind: Content_Kind,
 plan: fp.Plan,
 worker: task.Inbound_Workflow,
 revision, instance: Digest,
}

#assert(task.INBOUND_MAX_NODES <= host.MAX_NODES && task.INBOUND_MAX_STEPS <= host.MAX_STEPS)
#assert(task.INBOUND_MAX_NODES <= task.MAX_WORKFLOW_STEPS && task.INBOUND_MAX_STEPS <= task.MAX_WORKFLOW_STEPS)
#assert(task.INBOUND_MAX_SOURCE_BYTES == MAX_ITEM_BYTES && task.INBOUND_MAX_ID_BYTES == MAX_ID_BYTES)

@(private)
inbound_instance :: proc(revision: Digest) -> (digest: Digest) {
 revision := revision
 domain :: "noko/inbound-chat-reply/v1\x00"
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx, transmute([]u8)string(domain))
 sha2.update(&ctx, revision[:])
 sha2.final(&ctx, digest[:])
 return
}

// A bundle or a decoded format member stays on the ordinary compiler path.
// Source-only reads leave ordinary plans unbound and verify workers in full.
// The worker borrows source and arena, while a plan owns its decoded data.
@(private)
compile_definition :: proc(id: string, source, body: []u8, inputs: host.Inputs, a, arena: mem.Allocator, source_only := false) -> (Compiled_Definition, fp.Diagnostic, Error) {
 if !valid_id(id) || len(source) > MAX_ITEM_BYTES { return {}, {}, .Invalid_Input }
 if body == nil {
  worker, parsed := task.inbound_parse(id,string(source),arena,a)
  switch parsed {
  case .Worker:
   if !host.inputs_empty(inputs) { return {}, {code = .Unknown_Binding, phase = .Resolution, at = {root = .Bindings}}, .Invalid_Input }
   revision := bundle_hash(source)
   return {kind = .Inbound_Worker, worker = worker, revision = revision, instance = inbound_instance(revision)}, {}, .None
  case .Out_Of_Memory:
   return {}, {code = .Out_Of_Memory}, .Out_Of_Memory
  case .Invalid:
   return {}, {}, .Invalid_Input
  case .Malformed:
   // Keep the ordinary compiler's syntax diagnostics on a full load.
   if source_only { return {}, {}, .Invalid_Input }
  case .Ordinary:
  }
 }
 if source_only { return {kind = .Plan}, {}, .None }
 plan, diagnostic, err := compile_content(id,source,body,inputs,a)
 if err != .None { return {}, diagnostic, err }
 summary, ok := fp.summary(&plan)
 if !ok { fp.release(&plan); return {}, {}, .Invalid_Input }
 revision, instance := content_digests(summary,body)
 return {kind = .Plan, plan = plan, revision = revision, instance = instance}, {}, .None
}

@(private)
project_definition :: proc(definition: ^Compiled_Definition, view: ^host.View) -> Error {
 if definition.kind == .Plan {
  diagnostic := host.project(&definition.plan,view)
  if diagnostic.code == .Out_Of_Memory { return .Out_Of_Memory }
  if diagnostic.code != .None { return .Damaged_Snapshot }
 } else if definition.kind == .Inbound_Worker {
  graph := definition.worker
  view^ = {
   node_count = u32(len(graph.nodes)), step_count = u32(len(graph.steps)),
   max_issues = u32(graph.reachable),
  }
  for step, index in graph.steps {
   view.step_node[index] = u32(step.node)
   view.node_steps[step.node] += 1
   if step.next == task.NO_STEP { continue }
   edge := view.edge_count
   view.edge_from[edge], view.edge_to[edge] = u32(index), u32(step.next)
   view.edge_count += 1
  }
 } else {
  return .Damaged_Snapshot
 }
 view.revision, view.instance = definition.revision, definition.instance
 return .None
}
