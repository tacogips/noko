package main

import "core:fmt"
import "core:mem"
import "core:os"
import fp ".."
import local "../local"
import fr "../../flowrun"

now :: proc(ctx: rawptr) -> u64 {return 0}
compare :: proc(source: []u8, budget: u32, expected: string = "", expected_used: u32 = 0) -> bool {
 owned := make([]u8, len(source))
 defer delete(owned)
 copy(owned, source)
 legacy, code := fr.plan_compile(owned, context.allocator)
 if code != .None {return false}
 defer fr.plan_release(&legacy)
 plan, d := fp.compile(owned, nil, context.allocator)
 if d.code != .None {return false}
 defer fp.release(&plan)
 mem.zero_slice(owned)
 cfg := fr.Run_Config{run_id=1,max_steps=budget,deadline_ms=100}
 old := fr.run(legacy,cfg,fr.Host{now_ms=now},context.allocator)
 defer fr.run_result_release(&old)
 actual, diag := local.execute(&plan,fp.Capabilities{roles={.Compute}},cfg,local.Driver{now_ms=now},nil,context.allocator)
 defer fr.run_result_release(&actual)
 if expected_used != 0 && (old.used != expected_used || actual.used != expected_used || old.code != .None || actual.code != .None || string(fr.result_bytes(&old)) != expected || string(fr.result_bytes(&actual)) != expected) {return false}
 return diag.code == .None && old.code == actual.code && old.term == actual.term && old.used == actual.used && string(fr.result_bytes(&old)) == string(fr.result_bytes(&actual))
}

// Each case has an independent expected result for both public compilers.
// These invalid inputs must never produce an executable owner.
compare_rejection :: proc(source: string, legacy_expected: fr.Code, expected: fp.Code) -> bool {
 legacy, old_code := fr.plan_compile(transmute([]u8)source, context.allocator)
 defer fr.plan_release(&legacy)
 plan, diagnostic := fp.compile(transmute([]u8)source, nil, context.allocator)
 defer fp.release(&plan)
 if old_code != legacy_expected || diagnostic.code != expected || plan != nil {fmt.eprintln("rejection codes", old_code, diagnostic.code)}
 return old_code == legacy_expected && diagnostic.code == expected && plan == nil
}

Script :: struct {mode: int, starts, joins: int, prompt_ok: bool, ticket: fr.Ticket, ids_ok: bool}
runner_start :: proc(ctx: rawptr, job: ^fr.Job) -> bool {
 s := (^Script)(ctx)
 s.starts += 1
 s.prompt_ok = job.eff.input == "hello"
 s.ticket = job.eff.ticket
 s.ids_ok = job.eff.step_id == "a" && job.eff.node_id == "a"
 if s.mode == 1 {return false}
 if s.mode == 2 {fr.job_complete(job,.Failed,nil)} else {fr.job_complete(job,.Ok,transmute([]u8)job.eff.input)}
 return true
}
runner_join :: proc(ctx: rawptr, job: ^fr.Job) {(^Script)(ctx).joins += 1}
local_start :: proc(ctx: rawptr, slot: ^local.Slot) -> bool {
 s := (^Script)(ctx)
 s.starts += 1
 s.prompt_ok = slot.effect.input == "hello"
 s.ticket = slot.effect.ticket
 s.ids_ok = slot.effect.step_id == "a" && slot.effect.node_id == "a"
 if s.mode == 1 {return false}
 if s.mode == 2 {local.complete(slot,.Failed,nil)} else {local.complete(slot,.Ok,transmute([]u8)slot.effect.input)}
 return true
}
local_join :: proc(ctx: rawptr, slot: ^local.Slot) {(^Script)(ctx).joins += 1}

// Independent inspection oracle: source and binding storage are poisoned after
// compilation, while the owned plan must retain its shape and trusted export.
inspect_owned_plan :: proc() -> bool {
 source :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","requires":["db"],"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}},{"id":"w","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"worker","nodeId":"w"},{"id":"join","nodeId":"w"}],"parameters":[{"name":"p","type":"text","default":"default"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"worker","joinStepId":"join","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`
 input: [len(source)]u8
 copy(input[:], source)
 value := [3]u8{'b','a','r'}
 plan, d := fp.compile(input[:], {{"p", string(value[:])}}, context.allocator)
 defer fp.release(&plan)
 if d.code != .None {return false}
 mem.zero_slice(input[:])
 mem.zero_slice(value[:])
 s, ok := fp.summary(&plan)
 if !ok || s.id != "r" || s.nodes != 2 || s.steps != 3 || s.edges != 1 || s.parameters != 1 || s.dependencies != 1 {return false}
 name, size, _, param_ok := fp.parameter(&plan, 0)
 dep, _, dep_ok := fp.requirement(&plan, 0)
 e, edge_ok := fp.edge(&plan, 0)
 left, left_ok := fp.item(&plan, 0, 0)
 right, right_ok := fp.item(&plan, 0, 1)
 _, extra_ok := fp.item(&plan, 0, 2)
 if !param_ok || name != "p" || size != 3 || !dep_ok || dep != "db" || !edge_ok || !e.wave || e.items != 2 || e.concurrency != 2 || !left_ok || left != 4 || !right_ok || right != 5 || extra_ok {return false}
 exported: [len(source)]u8
 n, exported_ok := fp.export_source(&plan, exported[:])
 return exported_ok && n == len(source) && string(exported[:]) == source
}
compare_agent :: proc(source: []u8, mode: int) -> bool {
 old_plan, code := fr.plan_compile(source, context.allocator)
 if code != .None {return false}
 defer fr.plan_release(&old_plan)
 plan,d := fp.compile(source,nil,context.allocator)
 if d.code != .None {return false}
 defer fp.release(&plan)
 summary, ok := fp.summary(&plan)
 if !ok || summary.id != "r" || summary.nodes != 2 || summary.steps != 2 || summary.edges != 1 || summary.agents != 1 {return false}
 si, found := fp.find_step(&plan, "a")
 if !found {return false}
 sv, step_ok := fp.step(&plan, si)
 ni, node_found := fp.find_node(&plan, "a")
 nv, node_ok := fp.node(&plan, ni)
 ev, edge_ok := fp.edge(&plan, 0)
 if !step_ok || !node_found || !node_ok || !edge_ok || sv.id != "a" || sv.node != ni || nv.id != "a" || ev.source != summary.entry || ev.destination != si {return false}
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 cfg := fr.Run_Config{run_id=1,max_steps=256,deadline_ms=100,grant=&grant}
 old_script := Script{mode=mode}
 new_script := Script{mode=mode}
 old := fr.run(old_plan,cfg,fr.Host{ctx=&old_script,now_ms=now,start=runner_start,join=runner_join},context.allocator)
 defer fr.run_result_release(&old)
 actual,diag := local.execute(&plan,fp.Capabilities{roles={.Compute,.Assistant},agent=true},cfg,local.Driver{ctx=&new_script,now_ms=now,start=local_start,join=local_join},nil,context.allocator)
 defer fr.run_result_release(&actual)
 return diag.code == .None && old_script.ticket == new_script.ticket && old_script.ticket.run_id == 1 && old_script.ticket.serial == 2 && old_script.ticket.step == u32(si) && old_script.ticket.wave == 0 && old_script.ticket.item == 0 && old_script.ids_ok && new_script.ids_ok && old.code == actual.code && old.term == actual.term && old.used == actual.used && string(fr.result_bytes(&old)) == string(fr.result_bytes(&actual)) && old_script.starts == 1 && new_script.starts == 1 && old_script.joins == (mode == 1 ? 0 : 1) && new_script.joins == old_script.joins && old_script.prompt_ok && new_script.prompt_ok
}
run_comparisons :: proc() {
 if !inspect_owned_plan() {fmt.eprintln("owned inspection oracle failed"); os.exit(1)}
 fanout :: #load("../../../examples/workflows/fanout.json", string)
 branch :: `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":true}},{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"go"}}]}`
 fail :: `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"n","kind":"fail"}],"steps":[{"id":"a","nodeId":"n"}],"transitions":[]}`
 for source in ([?]string{fanout,branch,fail}) {
  for budget in ([?]u32{1,2,3,4,256}) {
   if !compare(transmute([]u8)source,budget) {fmt.eprintln("runner comparison failed"); os.exit(1)}
  }
 }
 // These hand-written byte oracles check each runner independently, including
 // exact escaping, repeated inputs, convergence, and two successive waves.
 escaped :: `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["x","x","a\"b","c\\d","line\nend","/","z","last"],"concurrency":2}}}]}`
 sequential :: `{"steps":[{"nodeId":"l","id":"a"},{"nodeId":"p","id":"w1"},{"nodeId":"p","id":"j1"},{"nodeId":"p","id":"w2"},{"nodeId":"p","id":"j2"}],"nodes":[{"text":"go","kind":"literal","id":"l"},{"kind":"pass","id":"p"}],"entryStepId":"a","id":"r","format":"noko-local-v1","transitions":[{"target":{"fanoutDecl":{"concurrency":1,"items":["one","two"]},"joinStepId":"j1","targetStepId":"w1","kind":"fanout"},"fromStepId":"a"},{"fromStepId":"j1","target":{"kind":"fanout","targetStepId":"w2","joinStepId":"j2","fanoutDecl":{"items":["three"],"concurrency":1}}}]}`
 converged :: `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"},{"id":"d","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"no"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":true}},{"fromStepId":"b","target":{"kind":"local","toStepId":"d"}},{"fromStepId":"c","target":{"kind":"local","toStepId":"d"}}]}`
 oracles := [?]struct {source, output: string, used: u32}{
  {fanout, `["left","right"]`, 4}, {branch, "go", 2}, {converged, "go", 3},
  {escaped, `["x","x","a\"b","c\\d","line\u000aend","/","z","last"]`, 10},
  {sequential, `["three"]`, 6},
 }
 for fixture, i in oracles {
  if !compare(transmute([]u8)fixture.source,256,fixture.output,fixture.used) {fmt.eprintln("independent runner oracle failed",i); os.exit(1)}
 }
 // Compare the same finite 256-issue workflow at both sides of the limit.
 boundary :: #load("../tests/issue-boundary-local.json", string)
 for budget in ([?]u32{255, 256}) {
  if !compare(transmute([]u8)boundary, budget) {fmt.eprintln("issue boundary runner comparison failed", budget); os.exit(1)}
 }
 agent :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 for mode in 0..=2 {
  if !compare_agent(transmute([]u8)string(agent), mode) {fmt.eprintln("agent runner comparison failed", mode); os.exit(1)}
 }
 invalid := [?]struct {source: string, old: fr.Code, new: fp.Code}{
  {`{`, .Invalid_Json, .Invalid_Json},
  {`{"format":"noko-local-v1","format":"noko-local-v1"}`, .Invalid_Plan, .Duplicate_Key},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"missing","nodes":[{"id":"n","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, .Invalid_Plan, .Missing_Entry},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"s"}}]}`, .Invalid_Plan, .Cycle},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"secret":"canary"}`, .Invalid_Plan, .Unsupported},
  // The whole JSON document is checked before schema errors are reported.
  {`{"format":"noko-local-v1","secret":"canary","nodes":[}`, .Invalid_Json, .Invalid_Json},
  // A duplicate field precedes missing required fields in the root object.
  {`{"format":"noko-local-v1","id":"r","id":"other"}`, .Invalid_Plan, .Duplicate_Key},
 }
 for fixture, i in invalid {
  if !compare_rejection(fixture.source, fixture.old, fixture.new) {fmt.eprintln("compiler rejection comparison failed", i); os.exit(1)}
 }
 fmt.println("runner comparisons including finite issue boundaries, five byte oracles and seven compiler rejections passed")
}

main :: proc() {
 track: mem.Tracking_Allocator
 mem.tracking_allocator_init(&track, context.allocator)
 defer mem.tracking_allocator_destroy(&track)
 context.allocator = mem.tracking_allocator(&track)
 run_comparisons()
 if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
  fmt.eprintfln("consumer memory error: %d leaks, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
  os.exit(1)
 }
 fmt.println("consumer memory: leaks=0 bad_frees=0")
}
