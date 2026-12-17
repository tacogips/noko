package main

import "core:fmt"
import "core:mem"
import "core:os"
import fp ".."
import local "../local"
import fr "../../flowrun"

now :: proc(ctx: rawptr) -> u64 {return 0}
compare :: proc(source: []u8, budget: u32) -> bool {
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

Script :: struct {mode: int, starts, joins: int, prompt_ok: bool}
runner_start :: proc(ctx: rawptr, job: ^fr.Job) -> bool {
 s := (^Script)(ctx)
 s.starts += 1
 s.prompt_ok = job.eff.input == "hello"
 if s.mode == 1 {return false}
 if s.mode == 2 {fr.job_complete(job,.Failed,nil)} else {fr.job_complete(job,.Ok,transmute([]u8)job.eff.input)}
 return true
}
runner_join :: proc(ctx: rawptr, job: ^fr.Job) {(^Script)(ctx).joins += 1}
local_start :: proc(ctx: rawptr, slot: ^local.Slot) -> bool {
 s := (^Script)(ctx)
 s.starts += 1
 s.prompt_ok = slot.effect.input == "hello"
 if s.mode == 1 {return false}
 if s.mode == 2 {local.complete(slot,.Failed,nil)} else {local.complete(slot,.Ok,transmute([]u8)slot.effect.input)}
 return true
}
local_join :: proc(ctx: rawptr, slot: ^local.Slot) {(^Script)(ctx).joins += 1}
compare_agent :: proc(source: []u8, mode: int) -> bool {
 old_plan, code := fr.plan_compile(source, context.allocator)
 if code != .None {return false}
 defer fr.plan_release(&old_plan)
 plan,d := fp.compile(source,nil,context.allocator)
 if d.code != .None {return false}
 defer fp.release(&plan)
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 cfg := fr.Run_Config{run_id=1,max_steps=256,deadline_ms=100,grant=&grant}
 old_script := Script{mode=mode}
 new_script := Script{mode=mode}
 old := fr.run(old_plan,cfg,fr.Host{ctx=&old_script,now_ms=now,start=runner_start,join=runner_join},context.allocator)
 defer fr.run_result_release(&old)
 actual,diag := local.execute(&plan,fp.Capabilities{roles={.Compute,.Assistant},agent=true},cfg,local.Driver{ctx=&new_script,now_ms=now,start=local_start,join=local_join},nil,context.allocator)
 defer fr.run_result_release(&actual)
 return diag.code == .None && old.code == actual.code && old.term == actual.term && old.used == actual.used && string(fr.result_bytes(&old)) == string(fr.result_bytes(&actual)) && old_script.starts == 1 && new_script.starts == 1 && old_script.joins == (mode == 1 ? 0 : 1) && new_script.joins == old_script.joins && old_script.prompt_ok && new_script.prompt_ok
}
main :: proc() {
 fanout :: #load("../../../examples/workflows/fanout.json", string)
 branch :: `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":true}},{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"go"}}]}`
 fail :: `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"n","kind":"fail"}],"steps":[{"id":"a","nodeId":"n"}],"transitions":[]}`
 for source in ([?]string{fanout,branch,fail}) {
  for budget in ([?]u32{1,2,3,4,256}) {
   if !compare(transmute([]u8)source,budget) {fmt.eprintln("runner comparison failed"); os.exit(1)}
  }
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
 fmt.println("eighteen runner comparisons and seven compiler rejections passed")
}
