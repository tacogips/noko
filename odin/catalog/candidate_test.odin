#+test
package catalog

import "core:testing"
import "core:mem"
import "base:runtime"
import fp "../flowplan"
import host "../planhost"

@(test)
candidate_compilation_and_identity :: proc(t: ^testing.T) {
 source := `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 plan, d, e := compile_candidate("demo", transmute([]u8)source, host.local_caps(false), context.allocator)
 testing.expect(t, e == .None && d.code == .None && plan != nil)
 summary, ok := fp.summary(&plan)
 testing.expect(t, ok && summary.id == "demo")
 fp.release(&plan)
 wrong, _, we := compile_candidate("other", transmute([]u8)source, host.local_caps(false), context.allocator)
 testing.expect(t, we == .Invalid_Input && wrong == nil)
 bad, diag, be := compile_candidate("demo", transmute([]u8)string("{}"), host.local_caps(false), context.allocator)
 testing.expect(t, be == .Invalid_Input && bad == nil && diag.code != .None)
}

Candidate_Allocation_Audit :: struct { attempts, fail_at, live: int }

candidate_audit_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 audit := (^Candidate_Allocation_Audit)(data)
 if mode == .Alloc || mode == .Alloc_Non_Zeroed {
  audit.attempts += 1
  if audit.attempts == audit.fail_at { return nil, .Out_Of_Memory }
 }
 result, err := runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
 if err == nil {
  if mode == .Alloc || mode == .Alloc_Non_Zeroed { audit.live += 1 }
  if mode == .Free && old_memory != nil { audit.live -= 1 }
 }
 return result, err
}

@(test)
candidate_allocation_failures_release_plan :: proc(t: ^testing.T) {
 source := `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 baseline := Candidate_Allocation_Audit{}
 allocator := mem.Allocator{procedure = candidate_audit_allocator, data = &baseline}
 plan, diag, err := compile_candidate("demo", transmute([]u8)source, host.local_caps(false), allocator)
 if !testing.expect(t, plan != nil && diag.code == .None && err == .None) { return }
 fp.release(&plan)
 testing.expect(t, baseline.live == 0 && baseline.attempts > 0)
 for index in 1..=baseline.attempts {
  audit := Candidate_Allocation_Audit{fail_at = index}
  failing := mem.Allocator{procedure = candidate_audit_allocator, data = &audit}
  failed, diagnostic, failure := compile_candidate("demo", transmute([]u8)source, host.local_caps(false), failing)
  testing.expect(t, failed == nil && failure == .Invalid_Input && diagnostic.code == .Out_Of_Memory)
  fp.release(&failed)
  testing.expect(t, audit.live == 0)
 }
}

@(test)
candidate_capability_admission :: proc(t: ^testing.T) {
 source := `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"hi"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"seed"},{"id":"x","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"x"}}]}`
 denied, diag, err := compile_candidate("t", transmute([]u8)source, host.local_caps(false), context.allocator)
 testing.expect(t, denied == nil && err == .Invalid_Input && diag.code == .Denied && diag.denial == .Agent)
 admitted, ok_diag, ok_err := compile_candidate("t", transmute([]u8)source, host.local_caps(true), context.allocator)
 testing.expect(t, admitted != nil && ok_err == .None && ok_diag.code == .None)
 fp.release(&admitted)
}

@(test)
candidate_definition_profile_admits_agent_without_grant :: proc(t: ^testing.T) {
 source := `{"format":"noko-plan-1","id":"t","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"hi"},{"id":"a","kind":"agent","role":"reviewer"}],"steps":[{"id":"s","nodeId":"seed"},{"id":"x","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"x"}}]}`
 // Registration admits agent and reviewer syntax independent of environment.
 plan, diag, err := compile_candidate("t", transmute([]u8)source, candidate_caps(), context.allocator)
 testing.expect(t, plan != nil && err == .None && diag.code == .None)
 fp.release(&plan)
 // The ordinary local runtime profile still denies it, so launch stays gated.
 denied, ddiag, derr := compile_candidate("t", transmute([]u8)source, host.local_caps(false), context.allocator)
 testing.expect(t, denied == nil && derr == .Invalid_Input && ddiag.code == .Denied)
 testing.expect(t, .Reviewer not_in host.local_caps(true).roles)
 testing.expect(t, .Reviewer in host.review_caps().roles)
}

BUNDLE_COMMAND :: `{"format":"noko-plan-2","id":"demo","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"n","kind":"command","command":{"argv":["/usr/bin/true"],"output":"status"}}],"steps":[{"id":"s","nodeId":"seed"},{"id":"c","nodeId":"n"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"c"}}]}`

@(test)
bundle_candidate_admits_only_the_bundle_profile :: proc(t: ^testing.T) {
 source := transmute([]u8)string(BUNDLE_COMMAND)
 entries := [?]Bundle_Entry{{path = BUNDLE_ROOT, kind = .File, bytes = source}}
 body, err := encode_bundle(entries[:],MAX_ITEM_BYTES,context.allocator)
 if !testing.expect_value(t,err,Error.None) { return }
 defer delete(body)
 for caps in ([4]fp.Capabilities{candidate_caps(),host.local_caps(true),host.runtime_caps(true,{}),host.review_caps()}) {
  denied, diagnostic, refusal := compile_candidate("demo",source,caps,context.allocator)
  testing.expect(t, denied == nil && refusal == .Invalid_Input && diagnostic.code == .Denied && diagnostic.denial == .Command)
  fp.release(&denied)
 }
 plan, diagnostic, failure := compile_bundle_candidate("demo",source,body,{},context.allocator)
 defer fp.release(&plan)
 view: host.View
 testing.expect(t, plan != nil && failure == .None && diagnostic.code == .None && host.project(&plan,&view).code == .None)
}
