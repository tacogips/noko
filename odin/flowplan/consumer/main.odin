package main

import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:thread"
import fp ".."
import local "../local"
import fr "../../flowrun"

fam_inspect, fam_pure, fam_agent, fam_reject, fam_ext, fam_wave, fam_preflight, fam_conc: int

must :: proc(ok: bool, label: string) {
 if !ok {fmt.eprintln("consumer check failed:", label); os.exit(1)}
}

fnv :: proc(s: string) -> u64 {
 h: u64 = 1469598103934665603
 for b in transmute([]u8)s {h = h ~ u64(b); h *= 1099511628211}
 return h
}

nth_index :: proc(s, needle: string, n: int) -> int {
 at := 0
 for i in 0..=n {
  found := strings.index(s[at:], needle)
  if found < 0 {return -1}
  at += found
  if i == n {return at}
  at += 1
 }
 return -1
}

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
 ok := diag.code == .None && old.code == actual.code && old.term == actual.term && old.used == actual.used && string(fr.result_bytes(&old)) == string(fr.result_bytes(&actual))
 if ok {fam_pure += 1}
 return ok
}

// Exact compiler rejection comparison: legacy code, new code, phase, byte
// offset of the marked token occurrence, related-location presence, and a
// formatted diagnostic that never contains fixture payload text.
compare_rejection :: proc(source: string, legacy_expected: fr.Code, expected: fp.Code, phase: fp.Phase, marker: string, occurrence: int, skip: int, has_related: bool) -> bool {
 legacy, old_code := fr.plan_compile(transmute([]u8)source, context.allocator)
 defer fr.plan_release(&legacy)
 plan, diagnostic := fp.compile(transmute([]u8)source, nil, context.allocator)
 defer fp.release(&plan)
 want_offset := len(source) if marker == "" else nth_index(source, marker, occurrence) + skip
 buf: [8192]u8
 n, formatted := fp.format_diagnostic(diagnostic, buf[:])
 text := string(buf[:n]) if formatted else "<unformatted>"
 ok := old_code == legacy_expected && diagnostic.code == expected && diagnostic.phase == phase && plan == nil &&
  int(diagnostic.at.offset) == want_offset && diagnostic.has_related == has_related &&
  !strings.contains(text, "canary")
 if !ok {
  fmt.eprintln("rejection mismatch: legacy", old_code, "want", legacy_expected, "| diag", text,
   "offset", diagnostic.at.offset, "want", want_offset, "related", diagnostic.has_related)
 }
 if ok {fam_reject += 1}
 return ok
}

// The inherited, parameter-bound plan and the handwritten local workflow
// have the same observable execution. The bound parameter selects the first
// fanout item, so substitution is observable in the joined output.
compare_inherited_wave :: proc() -> bool {
 source :: `{"format":"noko-plan-1","id":"r","extends":"base","parameters":[{"name":"p","type":"text","default":"unused"}],"nodes":[{"id":"seed","kind":"literal","text":{"param":"p"}}],"bases":[{"id":"base","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"old"},{"id":"worker","kind":"pass"}],"steps":[{"id":"s","nodeId":"seed"},{"id":"w","nodeId":"worker"},{"id":"j","nodeId":"worker"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":[{"param":"p"},"right"],"concurrency":2}}}]}]}`
 flattened :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"bound"},{"id":"worker","kind":"pass"}],"steps":[{"id":"s","nodeId":"seed"},{"id":"w","nodeId":"worker"},{"id":"j","nodeId":"worker"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`
 rejected, rejection := fr.plan_compile(transmute([]u8)string(source), context.allocator)
 defer fr.plan_release(&rejected)
 if rejection != .Invalid_Plan {return false}
 old_plan, old_code := fr.plan_compile(transmute([]u8)string(flattened), context.allocator)
 defer fr.plan_release(&old_plan)
 if old_code != .None {return false}
 owned := make([]u8, len(source))
 defer delete(owned)
 copy(owned, source)
 bound := make([]u8, 4)
 defer delete(bound)
 copy(bound, "left")
 plan, diagnostic := fp.compile(owned, {{"p", string(bound)}}, context.allocator)
 defer fp.release(&plan)
 if diagnostic.code != .None {return false}
 mem.zero_slice(owned)
 mem.zero_slice(bound)
 first, first_diag := fp.item_text(&plan, 0, 0)
 if first_diag.code != .None || first != "left" {return false}
 for budget in ([?]u32{1, 2, 3, 4, 256}) {
  cfg := fr.Run_Config{run_id=1,max_steps=budget,deadline_ms=100}
  old := fr.run(old_plan,cfg,fr.Host{now_ms=now},context.allocator)
  actual, d := local.execute(&plan,fp.Capabilities{roles={.Compute}},cfg,local.Driver{now_ms=now},nil,context.allocator)
  equal := d.code == .None && old.code == actual.code && old.term == actual.term && old.used == actual.used && string(fr.result_bytes(&old)) == string(fr.result_bytes(&actual))
  if budget >= 4 {equal = equal && old.code == .None && old.used == 4 && string(fr.result_bytes(&old)) == `["left","right"]`}
  fr.run_result_release(&old)
  fr.run_result_release(&actual)
  if !equal {return false}
 }
 fam_ext += 1
 return true
}

Script :: struct {
 mode: int, starts, joins: int, prompt_ok: bool, ticket: fr.Ticket, ids_ok: bool,
 reply, reply2: []u8, flip_after: int, calls: int,
 reply_buf: [48]u8,
 tickets: [16]fr.Ticket, n_tickets: int,
 prompt_len: [16]int, prompt_hash: [16]u64,
 prompt_copy: [16][48]u8, prompt_copy_len: [16]int,
}
record_prompt :: proc(s: ^Script, input: string) {
 i := s.starts
 if i < 16 {
  s.prompt_len[i] = len(input)
  s.prompt_hash[i] = fnv(input)
  if len(input) <= 48 {copy(s.prompt_copy[i][:], input); s.prompt_copy_len[i] = len(input)}
 }
}
finish :: proc(s: ^Script, mode: int, step_id: string, input: string) -> ([]u8, fr.Status, bool) {
 // Returns payload, status, and whether the job started.
 switch mode {
 case 0: return transmute([]u8)input, .Ok, true
 case 1: return nil, .Internal, false
 case 2: return nil, .Failed, true
 case 3: return s.reply, .Ok, true
 case 4:
  s.calls += 1
  return (s.reply if s.calls <= s.flip_after else s.reply2), .Ok, true
 case 5:
  if step_id == "s" {return s.reply, .Ok, true}
  n := copy(s.reply_buf[:], step_id)
  n += copy(s.reply_buf[n:], "-branch")
  return s.reply_buf[:n], .Ok, true
 }
 return nil, .Internal, true
}
runner_start :: proc(ctx: rawptr, job: ^fr.Job) -> bool {
 s := (^Script)(ctx)
 record_prompt(s, job.eff.input)
 if s.starts < 16 {s.tickets[s.n_tickets] = job.eff.ticket; s.n_tickets += 1}
 s.prompt_ok = job.eff.input == "hello"
 s.ticket = job.eff.ticket
 s.ids_ok = job.eff.step_id == "a" && job.eff.node_id == "a"
 payload, status, started := finish(s, s.mode, job.eff.step_id, job.eff.input)
 s.starts += 1
 if !started {return false}
 fr.job_complete(job, status, payload)
 return true
}
runner_join :: proc(ctx: rawptr, job: ^fr.Job) {(^Script)(ctx).joins += 1}
local_start :: proc(ctx: rawptr, slot: ^local.Slot) -> bool {
 s := (^Script)(ctx)
 record_prompt(s, slot.effect.input)
 if s.starts < 16 {s.tickets[s.n_tickets] = slot.effect.ticket; s.n_tickets += 1}
 s.prompt_ok = slot.effect.input == "hello"
 s.ticket = slot.effect.ticket
 s.ids_ok = slot.effect.step_id == "a" && slot.effect.node_id == "a"
 if s.mode == 6 { // recoverable refusal: only advisory plans may convert it
  s.starts += 1
  local.complete(slot, .Recoverable, nil)
  return true
 }
 payload, status, started := finish(s, s.mode, slot.effect.step_id, slot.effect.input)
 s.starts += 1
 if !started {return false}
 disp := local.Disposition.Ok
 #partial switch status {
 case .Failed: disp = .Failed
 case .Internal: disp = .Internal
 }
 local.complete(slot, disp, payload)
 return true
}
local_join :: proc(ctx: rawptr, slot: ^local.Slot) {(^Script)(ctx).joins += 1}

tickets_equal :: proc(a, b: ^Script) -> bool {
 if a.n_tickets != b.n_tickets {return false}
 for i in 0..<a.n_tickets {if a.tickets[i] != b.tickets[i] {return false}}
 return true
}
prompts_equal :: proc(a, b: ^Script) -> bool {
 if a.starts != b.starts {return false}
 for i in 0..<a.starts {
  if a.prompt_len[i] != b.prompt_len[i] || a.prompt_hash[i] != b.prompt_hash[i] {return false}
 }
 return true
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
 result_ok := diag.code == .None && old_script.ticket == new_script.ticket && old_script.ticket.run_id == 1 && old_script.ticket.serial == 2 && old_script.ticket.step == u32(si) && old_script.ticket.wave == 0 && old_script.ticket.item == 0 && old_script.ids_ok && new_script.ids_ok && old.code == actual.code && old.term == actual.term && old.used == actual.used && string(fr.result_bytes(&old)) == string(fr.result_bytes(&actual)) && old_script.starts == 1 && new_script.starts == 1 && old_script.joins == (mode == 1 ? 0 : 1) && new_script.joins == old_script.joins && old_script.prompt_ok && new_script.prompt_ok
 if result_ok {fam_agent += 1}
 return result_ok
}

// Deferred driver: completions happen only from wait (in the given item
// order) or from join (cancelled), so completion order is fully forced.
Deferred :: struct {
 order: [8]int, n_order: int, next: int,
 fail_item: int,
 starts, joins: int,
 slots: [4]^local.Slot, jobs: [4]^fr.Job,
 done: [4]bool,
 tickets: [4]fr.Ticket,
 prompt_hash: [4]u64, prompt_len: [4]int,
 items: [4]string,
 prompt_intact: bool,
 now: u64, advance_clock: bool, cancelled_flag: bool,
}
def_find_slot :: proc(d: ^Deferred, slot: ^local.Slot) -> int {
 for s, i in d.slots {if s == slot {return i}}
 return -1
}
def_find_job :: proc(d: ^Deferred, job: ^fr.Job) -> int {
 for j, i in d.jobs {if j == job {return i}}
 return -1
}
def_start_local :: proc(ctx: rawptr, slot: ^local.Slot) -> bool {
 d := (^Deferred)(ctx)
 i := d.starts
 if i < 4 {
  d.slots[i] = slot
  d.tickets[i] = slot.effect.ticket
  d.prompt_hash[i] = fnv(slot.effect.input)
  d.prompt_len[i] = len(slot.effect.input)
 }
 d.starts += 1
 return true
}
def_join_local :: proc(ctx: rawptr, slot: ^local.Slot) {
 d := (^Deferred)(ctx)
 d.joins += 1
 i := def_find_slot(d, slot)
 if i >= 0 {
  if fnv(slot.effect.input) != d.prompt_hash[i] {d.prompt_intact = false}
  if !d.done[i] {d.done[i] = true; local.complete(slot, .Cancelled, nil)}
 }
}
def_wait_local :: proc(ctx: rawptr, ms: u64) {
 d := (^Deferred)(ctx)
 if d.advance_clock {d.now += ms; return}
 if d.next >= d.n_order {return}
 item := d.order[d.next]
 d.next += 1
 for slot, i in d.slots {
  if slot != nil && !d.done[i] && int(d.tickets[i].item) == item {
   d.done[i] = true
   if item == d.fail_item {local.complete(slot, .Failed, nil)} else {local.complete(slot, .Ok, transmute([]u8)slot.effect.input)}
   return
  }
 }
}
def_start_fr :: proc(ctx: rawptr, job: ^fr.Job) -> bool {
 d := (^Deferred)(ctx)
 i := d.starts
 if i < 4 {
  d.jobs[i] = job
  d.tickets[i] = job.eff.ticket
  d.prompt_hash[i] = fnv(job.eff.input)
  d.prompt_len[i] = len(job.eff.input)
 }
 d.starts += 1
 return true
}
def_join_fr :: proc(ctx: rawptr, job: ^fr.Job) {
 d := (^Deferred)(ctx)
 d.joins += 1
 i := def_find_job(d, job)
 if i >= 0 {
  if fnv(job.eff.input) != d.prompt_hash[i] {d.prompt_intact = false}
  if !d.done[i] {d.done[i] = true; fr.job_complete(job, .Cancelled, nil)}
 }
}
def_wait_fr :: proc(ctx: rawptr, ms: u64) {
 d := (^Deferred)(ctx)
 if d.advance_clock {d.now += ms; return}
 if d.next >= d.n_order {return}
 item := d.order[d.next]
 d.next += 1
 for job, i in d.jobs {
  if job != nil && !d.done[i] && int(d.tickets[i].item) == item {
   d.done[i] = true
   if item == d.fail_item {fr.job_complete(job, .Failed, nil)} else {fr.job_complete(job, .Ok, transmute([]u8)job.eff.input)}
   return
  }
 }
}
def_now :: proc(ctx: rawptr) -> u64 {return (^Deferred)(ctx).now}
def_cancelled :: proc(ctx: rawptr) -> bool {return (^Deferred)(ctx).cancelled_flag}

compare_wave_agents :: proc(first: int, fail_item: int, expected: fr.Code, expected_used: u32, expected_output: string) -> bool {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"l"},{"id":"w","nodeId":"a"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`
 old_plan, code := fr.plan_compile(transmute([]u8)string(source), context.allocator)
 if code != .None {return false}
 defer fr.plan_release(&old_plan)
 plan, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if d.code != .None {return false}
 defer fp.release(&plan)
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 cfg := fr.Run_Config{run_id=7,max_steps=256,deadline_ms=100,grant=&grant}
 mk := proc(fail: int, first_item: int) -> Deferred {
  d := Deferred{fail_item=fail, prompt_intact=true, items={"left","right","",""}}
  if fail >= 0 {d.order[0] = first_item; d.n_order = 1} else {d.order[0] = first_item; d.order[1] = 1-first_item; d.n_order = 2}
  return d
 }
 old_d := mk(fail_item, first)
 new_d := mk(fail_item, first)
 old := fr.run(old_plan, cfg, fr.Host{ctx=&old_d,now_ms=def_now,start=def_start_fr,join=def_join_fr,wait=def_wait_fr}, context.allocator)
 defer fr.run_result_release(&old)
 actual, diag := local.execute(&plan, fp.Capabilities{roles={.Compute,.Assistant},agent=true}, cfg,
  local.Driver{ctx=&new_d,now_ms=def_now,start=def_start_local,join=def_join_local,wait=def_wait_local}, nil, context.allocator)
 defer fr.run_result_release(&actual)
 ok := diag.code == .None && old.code == expected && actual.code == expected && old.used == expected_used && actual.used == expected_used &&
  string(fr.result_bytes(&old)) == expected_output && string(fr.result_bytes(&actual)) == expected_output &&
  old_d.starts == 2 && new_d.starts == 2 && old_d.joins == 2 && new_d.joins == 2 &&
  old_d.prompt_intact && new_d.prompt_intact &&
  old_d.tickets[0] == new_d.tickets[0] && old_d.tickets[1] == new_d.tickets[1] &&
  old_d.tickets[0].serial == 2 && old_d.tickets[0].item == 0 && old_d.tickets[1].serial == 3 && old_d.tickets[1].item == 1 &&
  old_d.tickets[0].step == 1 && old_d.tickets[0].wave == 1 && old_d.tickets[0].run_id == 7
 for i in 0..<2 {
  if old_d.prompt_len[i] != len(old_d.items[old_d.tickets[i].item]) || new_d.prompt_len[i] != len(new_d.items[new_d.tickets[i].item]) {ok = false}
  if old_d.prompt_hash[i] != new_d.prompt_hash[i] {ok = false}
 }
 if ok {fam_wave += 1}
 return ok
}

// Agent branch: entry literal feeds agent s, whose scripted reply selects
// the equality or fallback agent. Only the chosen agent may launch.
compare_agent_branch :: proc(reversed: bool, reply: string, expected_step: u32, expected_output: string) -> bool {
 eq :: `{"fromStepId":"s","target":{"kind":"local","toStepId":"b","equals":"green"}}`
 other :: `{"fromStepId":"s","target":{"kind":"local","toStepId":"c","otherwise":true}}`
 head :: `{"format":"noko-local-v1","id":"r","entryStepId":"l","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],"steps":[{"id":"l","nodeId":"l"},{"id":"s","nodeId":"a"},{"id":"b","nodeId":"a"},{"id":"c","nodeId":"a"},{"id":"e","nodeId":"p"}],"transitions":[{"fromStepId":"l","target":{"kind":"local","toStepId":"s"}},`
 tail :: `,{"fromStepId":"b","target":{"kind":"local","toStepId":"e"}},{"fromStepId":"c","target":{"kind":"local","toStepId":"e"}}]}`
 built := strings.concatenate({head, other, ",", eq, tail} if reversed else {head, eq, ",", other, tail})
 defer delete(built)
 old_plan, code := fr.plan_compile(transmute([]u8)built, context.allocator)
 if code != .None {return false}
 defer fr.plan_release(&old_plan)
 plan, d := fp.compile(transmute([]u8)built, nil, context.allocator)
 if d.code != .None {return false}
 defer fp.release(&plan)
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 cfg := fr.Run_Config{run_id=3,max_steps=256,deadline_ms=100,grant=&grant}
 old_s := Script{mode=5, reply=transmute([]u8)reply}
 new_s := Script{mode=5, reply=transmute([]u8)reply}
 old := fr.run(old_plan, cfg, fr.Host{ctx=&old_s,now_ms=now,start=runner_start,join=runner_join}, context.allocator)
 defer fr.run_result_release(&old)
 actual, diag := local.execute(&plan, fp.Capabilities{roles={.Compute,.Assistant},agent=true}, cfg,
  local.Driver{ctx=&new_s,now_ms=now,start=local_start,join=local_join}, nil, context.allocator)
 defer fr.run_result_release(&actual)
 ok := diag.code == .None && old.code == .None && actual.code == .None && old.used == 4 && actual.used == 4 &&
  string(fr.result_bytes(&old)) == expected_output && string(fr.result_bytes(&actual)) == expected_output &&
  old_s.starts == 2 && new_s.starts == 2 && old_s.joins == 2 && new_s.joins == 2 &&
  tickets_equal(&old_s, &new_s) && prompts_equal(&old_s, &new_s) &&
  old_s.tickets[1].step == expected_step && new_s.tickets[1].step == expected_step &&
  new_s.prompt_copy_len[1] == len(reply) && string(new_s.prompt_copy[1][:len(reply)]) == reply &&
  new_s.prompt_copy_len[0] == 2 && string(new_s.prompt_copy[0][:2]) == "go"
 if ok {fam_agent += 1}
 return ok
}

// Agent result validity is decided by the real runner settlement on both
// paths: empty, blank, NUL, invalid UTF-8 and oversized replies fail.
compare_agent_invalid :: proc(reply: []u8, valid: bool) -> bool {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 old_plan, code := fr.plan_compile(transmute([]u8)string(source), context.allocator)
 if code != .None {return false}
 defer fr.plan_release(&old_plan)
 plan, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if d.code != .None {return false}
 defer fp.release(&plan)
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 cfg := fr.Run_Config{run_id=1,max_steps=256,deadline_ms=100,grant=&grant}
 old_s := Script{mode=3, reply=reply}
 new_s := Script{mode=3, reply=reply}
 old := fr.run(old_plan, cfg, fr.Host{ctx=&old_s,now_ms=now,start=runner_start,join=runner_join}, context.allocator)
 defer fr.run_result_release(&old)
 actual, diag := local.execute(&plan, fp.Capabilities{roles={.Compute,.Assistant},agent=true}, cfg,
  local.Driver{ctx=&new_s,now_ms=now,start=local_start,join=local_join}, nil, context.allocator)
 defer fr.run_result_release(&actual)
 want_code := fr.Code.None if valid else fr.Code.Failed
 ok := diag.code == .None && old.code == want_code && actual.code == want_code && old.used == 2 && actual.used == 2 &&
  old_s.starts == 1 && new_s.starts == 1 && old_s.joins == 1 && new_s.joins == 1 &&
  tickets_equal(&old_s, &new_s) && prompts_equal(&old_s, &new_s)
 if valid {
  ok = ok && len(fr.result_bytes(&old)) == len(reply) && len(fr.result_bytes(&actual)) == len(reply)
  for b in fr.result_bytes(&actual) {if b != 'a' {ok = false}}
 } else {
  ok = ok && len(fr.result_bytes(&old)) == 0 && len(fr.result_bytes(&actual)) == 0 && old.term == .Failed && actual.term == .Failed
 }
 if ok {fam_agent += 1}
 return ok
}

// Cancellation before first issue and deadline expiry after launch must
// agree between the direct runner and the bridge, including physical join.
compare_cancel_deadline :: proc() -> bool {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 old_plan, code := fr.plan_compile(transmute([]u8)string(source), context.allocator)
 if code != .None {return false}
 defer fr.plan_release(&old_plan)
 plan, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if d.code != .None {return false}
 defer fp.release(&plan)
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 caps := fp.Capabilities{roles={.Compute,.Assistant},agent=true}
 cfg := fr.Run_Config{run_id=1,max_steps=256,deadline_ms=100,grant=&grant}
 old_d := Deferred{cancelled_flag=true, prompt_intact=true}
 new_d := Deferred{cancelled_flag=true, prompt_intact=true}
 old := fr.run(old_plan, cfg, fr.Host{ctx=&old_d,now_ms=def_now,start=def_start_fr,join=def_join_fr,wait=def_wait_fr,cancelled=def_cancelled}, context.allocator)
 defer fr.run_result_release(&old)
 actual, diag := local.execute(&plan, caps, cfg, local.Driver{ctx=&new_d,now_ms=def_now,start=def_start_local,join=def_join_local,wait=def_wait_local,cancelled=def_cancelled}, nil, context.allocator)
 defer fr.run_result_release(&actual)
 if !(diag.code == .None && old.code == .Cancelled && actual.code == .Cancelled && old.used == 0 && actual.used == 0 && old_d.starts == 0 && new_d.starts == 0 && old_d.joins == 0 && new_d.joins == 0) {return false}
 cfg2 := fr.Run_Config{run_id=1,max_steps=256,deadline_ms=2,grant=&grant}
 old_d = Deferred{advance_clock=true, prompt_intact=true}
 new_d = Deferred{advance_clock=true, prompt_intact=true}
 old2 := fr.run(old_plan, cfg2, fr.Host{ctx=&old_d,now_ms=def_now,start=def_start_fr,join=def_join_fr,wait=def_wait_fr}, context.allocator)
 defer fr.run_result_release(&old2)
 actual2, diag2 := local.execute(&plan, caps, cfg2, local.Driver{ctx=&new_d,now_ms=def_now,start=def_start_local,join=def_join_local,wait=def_wait_local}, nil, context.allocator)
 defer fr.run_result_release(&actual2)
 ok := diag2.code == .None && old2.code == .Timeout && actual2.code == .Timeout && old2.term == actual2.term && old2.used == 2 && actual2.used == 2 &&
  old_d.starts == 1 && new_d.starts == 1 && old_d.joins == 1 && new_d.joins == 1 && old_d.prompt_intact && new_d.prompt_intact &&
  len(fr.result_bytes(&old2)) == 0 && len(fr.result_bytes(&actual2)) == 0 &&
  old_d.tickets[0] == new_d.tickets[0]
 if ok {fam_agent += 1}
 return ok
}

// Direct preflight parity for clock-only pure plans, missing clock, denial
// (including an untaken agent arm) and malformed grants. No driver starts.
compare_preflight :: proc() -> bool {
 pure :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 agent_src :: `{"format":"noko-local-v1","id":"r","entryStepId":"l","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"},{"id":"a","kind":"agent"}],"steps":[{"id":"l","nodeId":"l"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"a"}],"transitions":[{"fromStepId":"l","target":{"kind":"local","toStepId":"b","equals":"go"}},{"fromStepId":"l","target":{"kind":"local","toStepId":"c","otherwise":true}}]}`
 p, d := fp.compile(transmute([]u8)string(pure), nil, context.allocator)
 if d.code != .None {return false}
 defer fp.release(&p)
 old_pure, code := fr.plan_compile(transmute([]u8)string(pure), context.allocator)
 if code != .None {return false}
 defer fr.plan_release(&old_pure)
 cfg := fr.Run_Config{run_id=1,max_steps=1,deadline_ms=100}
 r1 := fr.run(old_pure, cfg, fr.Host{now_ms=now}, context.allocator)
 defer fr.run_result_release(&r1)
 r2, dg := local.execute(&p, fp.Capabilities{roles={.Compute}}, cfg, local.Driver{now_ms=now}, nil, context.allocator)
 defer fr.run_result_release(&r2)
 if !(dg.code == .None && r1.code == .None && r2.code == .None && string(fr.result_bytes(&r1)) == "x" && string(fr.result_bytes(&r2)) == "x") {return false}
 od := Deferred{prompt_intact=true}; nd := Deferred{prompt_intact=true}
 r3 := fr.run(old_pure, cfg, fr.Host{ctx=&od,start=def_start_fr,join=def_join_fr}, context.allocator)
 defer fr.run_result_release(&r3)
 r4, dg4 := local.execute(&p, fp.Capabilities{roles={.Compute}}, cfg, local.Driver{ctx=&nd,start=def_start_local,join=def_join_local}, nil, context.allocator)
 defer fr.run_result_release(&r4)
 if !(r3.code == .Internal && dg4.code == .Internal && dg4.at.segments[0].field == "driver" && od.starts == 0 && nd.starts == 0) {return false}
 bad := fr.Grant{executable="relative",working_dir="/tmp",home="/tmp"}
 cfg_bad := cfg; cfg_bad.grant = &bad
 r5 := fr.run(old_pure, cfg_bad, fr.Host{now_ms=now}, context.allocator)
 defer fr.run_result_release(&r5)
 r6, dg6 := local.execute(&p, fp.Capabilities{roles={.Compute}}, cfg_bad, local.Driver{ctx=&nd,now_ms=def_now,start=def_start_local,join=def_join_local}, nil, context.allocator)
 defer fr.run_result_release(&r6)
 if !(r5.code == .Usage && dg6.code == .Usage && nd.starts == 0) {return false}
 pa, da := fp.compile(transmute([]u8)string(agent_src), nil, context.allocator)
 if da.code != .None {return false}
 defer fp.release(&pa)
 old_agent, code2 := fr.plan_compile(transmute([]u8)string(agent_src), context.allocator)
 if code2 != .None {return false}
 defer fr.plan_release(&old_agent)
 nd = Deferred{prompt_intact=true}; od = Deferred{prompt_intact=true}
 cfg3 := fr.Run_Config{run_id=1,max_steps=256,deadline_ms=100}
 r7 := fr.run(old_agent, cfg3, fr.Host{ctx=&od,now_ms=def_now,start=def_start_fr,join=def_join_fr}, context.allocator)
 defer fr.run_result_release(&r7)
 r8, dg8 := local.execute(&pa, fp.Capabilities{roles={.Compute,.Assistant},agent=true}, cfg3, local.Driver{ctx=&nd,now_ms=def_now,start=def_start_local,join=def_join_local}, nil, context.allocator)
 defer fr.run_result_release(&r8)
 if !(r7.code == .Denied && dg8.code == .Denied && len(fr.result_bytes(&r7)) == 0 && od.starts == 0 && nd.starts == 0) {return false}
 r9, dg9 := local.execute(&pa, fp.Capabilities{roles={.Compute}}, cfg3, local.Driver{ctx=&nd,now_ms=def_now,start=def_start_local,join=def_join_local}, nil, context.allocator)
 defer fr.run_result_release(&r9)
 if !(dg9.code == .Denied && nd.starts == 0) {return false}
 fam_preflight += 1
 return true
}

// Prefix and constant projections are compared against finite equivalents
// run through the current compiler and runner with identical prompts.
compare_projections :: proc() -> bool {
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 caps := fp.Capabilities{roles={.Compute,.Assistant},agent=true}
 run_pair :: proc(extended, plain: string, bindings: []fp.Binding, want_prompt: string, grant: ^fr.Grant, caps: fp.Capabilities) -> bool {
  plan, d := fp.compile(transmute([]u8)extended, bindings, context.allocator)
  if d.code != .None {return false}
  defer fp.release(&plan)
  old_plan, code := fr.plan_compile(transmute([]u8)plain, context.allocator)
  if code != .None {return false}
  defer fr.plan_release(&old_plan)
  cfg := fr.Run_Config{run_id=5,max_steps=256,deadline_ms=100,grant=grant}
  old_s := Script{mode=0}
  new_s := Script{mode=0}
  old := fr.run(old_plan, cfg, fr.Host{ctx=&old_s,now_ms=now,start=runner_start,join=runner_join}, context.allocator)
  defer fr.run_result_release(&old)
  actual, diag := local.execute(&plan, caps, cfg, local.Driver{ctx=&new_s,now_ms=now,start=local_start,join=local_join}, nil, context.allocator)
  defer fr.run_result_release(&actual)
  return diag.code == .None && old.code == .None && actual.code == .None && old.used == actual.used &&
   string(fr.result_bytes(&old)) == want_prompt && string(fr.result_bytes(&actual)) == want_prompt &&
   old_s.starts == 1 && new_s.starts == 1 && tickets_equal(&old_s, &new_s) && prompts_equal(&old_s, &new_s) &&
   new_s.prompt_copy_len[0] == len(want_prompt) && string(new_s.prompt_copy[0][:len(want_prompt)]) == want_prompt
 }
 prefix_ext :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a","input":{"kind":"prefix","value":"hi "}}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 prefix_plain :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hi hello"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 if !run_pair(string(prefix_ext), string(prefix_plain), nil, "hi hello", &grant, caps) {return false}
 const_ext :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","parameters":[{"name":"kbd","type":"text"}],"nodes":[{"id":"l","kind":"literal","text":"ignored"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a","input":{"kind":"constant","value":{"param":"kbd"}}}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 const_plain :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"fixed"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 if !run_pair(string(const_ext), string(const_plain), {{"kbd", "fixed"}}, "fixed", &grant, caps) {return false}
 fam_ext += 1
 return true
}

// Advisory recovery converts only an explicit recoverable refusal, once,
// with the disposition recorded by serial. The finite equivalent returns
// the same fallback text directly through the current runner.
compare_advisory :: proc() -> bool {
 source :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a","input":{"kind":"prefix","value":"hi "},"failurePolicy":{"kind":"advisory","text":"fallback"}},{"id":"end","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"end"}}]}`
 plain :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hi hello"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"},{"id":"end","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"end"}}]}`
 plan, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if d.code != .None {return false}
 defer fp.release(&plan)
 old_plan, code := fr.plan_compile(transmute([]u8)string(plain), context.allocator)
 if code != .None {return false}
 defer fr.plan_release(&old_plan)
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 caps := fp.Capabilities{roles={.Compute,.Assistant},agent=true}
 cfg := fr.Run_Config{run_id=1,max_steps=256,deadline_ms=100,grant=&grant}
 old_s := Script{mode=3, reply=transmute([]u8)string("fallback")}
 new_s := Script{mode=6}
 old := fr.run(old_plan, cfg, fr.Host{ctx=&old_s,now_ms=now,start=runner_start,join=runner_join}, context.allocator)
 defer fr.run_result_release(&old)
 observations: local.Observations
 actual, diag := local.execute(&plan, caps, cfg, local.Driver{ctx=&new_s,now_ms=now,start=local_start,join=local_join}, &observations, context.allocator)
 defer fr.run_result_release(&actual)
 ok := diag.code == .None && old.code == .None && actual.code == .None && old.used == 3 && actual.used == 3 &&
  string(fr.result_bytes(&old)) == "fallback" && string(fr.result_bytes(&actual)) == "fallback" &&
  old_s.starts == 1 && new_s.starts == 1 && old_s.joins == 1 && new_s.joins == 1 &&
  tickets_equal(&old_s, &new_s) && prompts_equal(&old_s, &new_s) &&
  observations.dispositions[1] == .Recoverable
 // A non-advisory plan must not convert the same refusal into success.
 plain_plan, d2 := fp.compile(transmute([]u8)string(plain), nil, context.allocator)
 if d2.code != .None {return false}
 defer fp.release(&plain_plan)
 refuse := Script{mode=6}
 failed, diag2 := local.execute(&plain_plan, caps, cfg, local.Driver{ctx=&refuse,now_ms=now,start=local_start,join=local_join}, nil, context.allocator)
 defer fr.run_result_release(&failed)
 ok = ok && diag2.code == .None && failed.code == .Failed && len(fr.result_bytes(&failed)) == 0
 if ok {fam_ext += 1}
 return ok
}

// Invalid agent output is never advisory recovery: an Ok completion with
// empty or oversized bytes fails settlement on both the direct runner and
// the bridge, even under an advisory policy. Only the explicit
// recoverable disposition recorded above may select the fallback.
compare_advisory_invalid :: proc() -> bool {
 source :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a","input":{"kind":"prefix","value":"hi "},"failurePolicy":{"kind":"advisory","text":"fallback"}},{"id":"end","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"end"}}]}`
 plain :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hi hello"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"},{"id":"end","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"end"}}]}`
 plan, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if d.code != .None {return false}
 defer fp.release(&plan)
 old_plan, code := fr.plan_compile(transmute([]u8)string(plain), context.allocator)
 if code != .None {return false}
 defer fr.plan_release(&old_plan)
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 caps := fp.Capabilities{roles={.Compute,.Assistant},agent=true}
 cfg := fr.Run_Config{run_id=1,max_steps=256,deadline_ms=100,grant=&grant}
 big_reply := make([]u8, 4097)
 defer delete(big_reply)
 for &b in big_reply {b = 'a'}
 replies := [?]struct{reply: []u8}{
  {transmute([]u8)string("")},
  {big_reply},
 }
 ok := true
 for c in replies {
  old_s := Script{mode=3, reply=c.reply}
  new_s := Script{mode=3, reply=c.reply}
  old := fr.run(old_plan, cfg, fr.Host{ctx=&old_s,now_ms=now,start=runner_start,join=runner_join}, context.allocator)
  observations: local.Observations
  actual, diag := local.execute(&plan, caps, cfg, local.Driver{ctx=&new_s,now_ms=now,start=local_start,join=local_join}, &observations, context.allocator)
  ok = ok && diag.code == .None && old.code == .Failed && actual.code == .Failed &&
   old.term == .Failed && actual.term == .Failed && old.used == 2 && actual.used == 2 &&
   len(fr.result_bytes(&old)) == 0 && len(fr.result_bytes(&actual)) == 0 &&
   old_s.starts == 1 && new_s.starts == 1 && old_s.joins == 1 && new_s.joins == 1 &&
   tickets_equal(&old_s, &new_s) && prompts_equal(&old_s, &new_s) &&
   observations.dispositions[1] == .Ok
  fr.run_result_release(&old)
  fr.run_result_release(&actual)
 }
 if ok {fam_ext += 1}
 return ok
}

// Bounded cycles: loop exit exactly on the final issued unit succeeds, one
// unit fewer stops before the sink, and the authored ceiling caps a larger
// caller budget. Ticket serials map one-to-one onto the unrolled finite
// equivalent through the current runner.
compare_loops :: proc() -> bool {
 source :: `{"format":"noko-plan-1","id":"r","maxIssues":10,"entryStepId":"l","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],"steps":[{"id":"l","nodeId":"l"},{"id":"a","nodeId":"a"},{"id":"e","nodeId":"p"}],"transitions":[{"fromStepId":"l","target":{"kind":"local","toStepId":"a"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"a","equals":"go"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"e","otherwise":true}}]}`
 unrolled :: `{"format":"noko-local-v1","id":"r","entryStepId":"l","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],"steps":[{"id":"l","nodeId":"l"},{"id":"a1","nodeId":"a"},{"id":"a2","nodeId":"a"},{"id":"a3","nodeId":"a"},{"id":"e","nodeId":"p"}],"transitions":[{"fromStepId":"l","target":{"kind":"local","toStepId":"a1"}},{"fromStepId":"a1","target":{"kind":"local","toStepId":"a2"}},{"fromStepId":"a2","target":{"kind":"local","toStepId":"a3"}},{"fromStepId":"a3","target":{"kind":"local","toStepId":"e"}}]}`
 plan, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if d.code != .None {return false}
 defer fp.release(&plan)
 old_plan, code := fr.plan_compile(transmute([]u8)string(unrolled), context.allocator)
 if code != .None {return false}
 defer fr.plan_release(&old_plan)
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 caps := fp.Capabilities{roles={.Compute,.Assistant},agent=true}
 go_reply := transmute([]u8)string("go")
 stop_reply := transmute([]u8)string("stop")
 results_ok := true
 for budget in ([?]u32{4, 5, 256}) {
  cfg := fr.Run_Config{run_id=9,max_steps=budget,deadline_ms=100,grant=&grant}
  new_s := Script{mode=4, reply=go_reply, reply2=stop_reply, flip_after=2}
  actual, diag := local.execute(&plan, caps, cfg, local.Driver{ctx=&new_s,now_ms=now,start=local_start,join=local_join}, nil, context.allocator)
  old_s := Script{mode=4, reply=go_reply, reply2=stop_reply, flip_after=2}
  old := fr.run(old_plan, cfg, fr.Host{ctx=&old_s,now_ms=now,start=runner_start,join=runner_join}, context.allocator)
  same := diag.code == .None && old.code == actual.code && old.term == actual.term && old.used == actual.used &&
   string(fr.result_bytes(&old)) == string(fr.result_bytes(&actual)) &&
   old_s.n_tickets == new_s.n_tickets && old_s.starts == new_s.starts
  for i in 0..<min(old_s.n_tickets, new_s.n_tickets) {
   // Serials map 1:1; local steps cycle [1,1,1], unrolled steps are [1,2,3].
   if old_s.tickets[i].serial != new_s.tickets[i].serial || old_s.tickets[i].run_id != new_s.tickets[i].run_id {same = false}
   if new_s.tickets[i].step != 1 {same = false}
  }
  if budget == 4 {same = same && actual.code == .Step_Limit && actual.used == 4}
  if budget >= 5 {same = same && actual.code == .None && actual.used == 5 && string(fr.result_bytes(&actual)) == "stop"}
  results_ok = results_ok && same
  fr.run_result_release(&old)
  fr.run_result_release(&actual)
 }
 // Pure self-loop: the authored ceiling wins over a larger caller budget.
 loop_src :: `{"format":"noko-plan-1","id":"r","maxIssues":3,"entryStepId":"l","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"l","nodeId":"l"},{"id":"p","nodeId":"p"},{"id":"e","nodeId":"p"}],"transitions":[{"fromStepId":"l","target":{"kind":"local","toStepId":"p"}},{"fromStepId":"p","target":{"kind":"local","toStepId":"p","equals":"go"}},{"fromStepId":"p","target":{"kind":"local","toStepId":"e","otherwise":true}}]}`
 lp, dl := fp.compile(transmute([]u8)string(loop_src), nil, context.allocator)
 if dl.code != .None {return false}
 defer fp.release(&lp)
 lr, dl2 := local.execute(&lp, fp.Capabilities{roles={.Compute}}, fr.Run_Config{run_id=1,max_steps=256,deadline_ms=100}, local.Driver{now_ms=now}, nil, context.allocator)
 defer fr.run_result_release(&lr)
 results_ok = results_ok && dl2.code == .None && lr.code == .Step_Limit && lr.used == 3
 if results_ok {fam_ext += 1}
 return results_ok
}

// Independent inspection oracle: source and binding storage are poisoned
// after compilation, while the owned plan retains shape and trusted export.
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
 ok = exported_ok && n == len(source) && string(exported[:]) == source
 if ok {fam_inspect += 1}
 return ok
}

// Cross-check every inspection accessor of one finite example against the
// current runner's own plan records and hand-written expected counts.
inspect_finite :: proc(source: string, want_nodes, want_steps, want_edges, want_agents: u32) -> bool {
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
 s, ok := fp.summary(&plan)
 if !ok || s.nodes != want_nodes || s.steps != want_steps || s.edges != want_edges || s.agents != want_agents ||
  u32(s.entry) != u32(legacy.entry) || int(s.nodes) != legacy.n_nodes || int(s.steps) != legacy.n_steps || int(s.agents) != legacy.agents {return false}
 for i in 0..<s.nodes {
  nv, vok := fp.node(&plan, fp.Node_Index(i))
  if !vok || nv.id != fr.plan_text(legacy, legacy.nodes[i].id) || int(nv.kind) != int(legacy.nodes[i].kind) {return false}
  ni, found := fp.find_node(&plan, nv.id)
  if !found || u32(ni) != i {return false}
  if nv.kind == .Literal {
   txt, td := fp.literal(&plan, fp.Node_Index(i))
   if td.code != .None || txt != fr.plan_text(legacy, legacy.nodes[i].text) {return false}
  }
 }
 total_edges: u32
 for i in 0..<s.steps {
  sv, vok := fp.step(&plan, fp.Step_Index(i))
  if !vok || sv.id != fr.plan_step_id(legacy, i) || u32(sv.node) != legacy.steps[i].node {return false}
  si, found := fp.find_step(&plan, sv.id)
  if !found || u32(si) != i {return false}
  // A step ID must not resolve in the node namespace unless a node shares it.
  _, node_found := fp.find_node(&plan, sv.id)
  shared := false
  for j in 0..<s.nodes {nv, _ := fp.node(&plan, fp.Node_Index(j)); if nv.id == sv.id {shared = true}}
  if node_found != shared {return false}
  switch sv.route {
  case .Finish:
  case .Local:
   total_edges += 1
   e, eok := fp.edge(&plan, sv.first)
   if !eok || e.source != fp.Step_Index(i) || u32(e.destination) != legacy.steps[i].a {return false}
  case .Branch:
   total_edges += 2
   e0, ok0 := fp.edge(&plan, sv.first)
   e1, ok1 := fp.edge(&plan, sv.first+1)
   if !ok0 || !ok1 || u32(e0.destination) != legacy.steps[i].a || u32(e1.destination) != legacy.steps[i].b {return false}
   operand, od := fp.operand(&plan, sv.first)
   if od.code != .None || operand != fr.plan_text(legacy, legacy.steps[i].eq) {return false}
   branch_ok, branch_diag := fp.route(&plan, fp.Step_Index(i), operand)
   nxt, is_next := branch_ok.(fp.Next)
   if branch_diag.code != .None || !is_next || u32(nxt.step) != legacy.steps[i].a {return false}
  case .Fanout:
   total_edges += 1
   e, eok := fp.edge(&plan, sv.first)
   if !eok || !e.wave || u32(e.destination) != legacy.steps[i].a || u32(e.join) != legacy.steps[i].b ||
    e.items != legacy.steps[i].n_items || e.concurrency != legacy.steps[i].conc {return false}
   for k in 0..<e.items {
    txt, td := fp.item_text(&plan, sv.first, k)
    if td.code != .None || txt != fr.plan_item(legacy, i, k) {return false}
   }
  }
  // Route agreement with the current runner on probe outputs.
  step_node, _ := fp.node(&plan, sv.node)
  if step_node.kind == .Fail {
   _, rd := fp.route(&plan, fp.Step_Index(i), "go")
   if rd.code != .Usage {return false}
   continue
  }
  if legacy.steps[i].role == .Worker {
   _, rd := fp.route(&plan, fp.Step_Index(i), "go")
   if rd.code != .Usage {return false}
   continue
  }
  for probe in ([?]string{"", "go", "green"}) {
   got, rd := fp.route(&plan, fp.Step_Index(i), probe)
   if rd.code != .None {return false}
   want := fr.plan_route(legacy, i, transmute([]u8)probe)
   switch r in got {
   case fp.Finish: if want.kind != .Sink {return false}
   case fp.Next: if want.kind != .Local || want.next != u32(r.step) {return false}
   case fp.Wave:
    e, eok := fp.edge(&plan, r.edge)
    if !eok || want.kind != .Fanout || want.worker != u32(e.destination) || want.join != u32(e.join) || want.n != e.items || want.c != e.concurrency {return false}
   }
  }
 }
 if total_edges != want_edges {return false}
 fam_inspect += 1
 return true
}

// Compile-time extension cases: projection overflow at the join, a missing
// dependency on an untaken arm, an invalid replaced row, escape-decoded
// aliases, and an inheritance cycle.
extension_compile_cases :: proc() -> bool {
 // Projection overflow: a one-byte prefix on an agent join whose incoming
 // bound is already the 196633-byte cap.
 item, _ := strings.repeat("\\u0001", 4096)
 defer delete(item)
 b: strings.Builder
 strings.builder_init(&b, context.allocator)
 defer strings.builder_destroy(&b)
 strings.write_string(&b, `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"a","input":{"kind":"prefix","value":"x"}}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":[`)
 for i in 0..<8 {
  if i > 0 {strings.write_string(&b, ",")}
  strings.write_string(&b, "\""); strings.write_string(&b, item); strings.write_string(&b, "\"")
 }
 strings.write_string(&b, `],"concurrency":2}}`)
 strings.write_string(&b, `}]}`)
 big := strings.to_string(b)
 p, d := fp.compile(transmute([]u8)big, nil, context.allocator)
 if !(p == nil && d.code == .Projection_Limit && d.phase == .Graph) {fmt.eprintln("projection overflow", d.code, d.phase); return false}
 fp.release(&p)
 // Missing dependency on an untaken branch denies admission and execution
 // with zero dispatches, even though the branch would not run.
 dep_src :: `{"format":"noko-plan-1","id":"r","entryStepId":"l","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"},{"id":"a","kind":"agent","requires":["db"]}],"steps":[{"id":"l","nodeId":"l"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"a"}],"transitions":[{"fromStepId":"l","target":{"kind":"local","toStepId":"b","equals":"go"}},{"fromStepId":"l","target":{"kind":"local","toStepId":"c","otherwise":true}}]}`
 dp, dd := fp.compile(transmute([]u8)string(dep_src), nil, context.allocator)
 if dd.code != .None {return false}
 defer fp.release(&dp)
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 caps := fp.Capabilities{roles={.Compute,.Assistant},agent=true}
 ad := fp.admit(&dp, caps)
 if !(ad.code == .Denied && ad.denial == .Dependency) {return false}
 nd := Deferred{prompt_intact=true}
 cfg := fr.Run_Config{run_id=1,max_steps=256,deadline_ms=100,grant=&grant}
 rr, dg := local.execute(&dp, caps, cfg, local.Driver{ctx=&nd,now_ms=def_now,start=def_start_local,join=def_join_local}, nil, context.allocator)
 defer fr.run_result_release(&rr)
 if !(dg.code == .Denied && nd.starts == 0) {return false}
 caps.dependencies = {"db"}
 rr2, dg2 := local.execute(&dp, caps, cfg, local.Driver{ctx=&nd,now_ms=def_now,start=def_start_local,join=def_join_local}, nil, context.allocator)
 defer fr.run_result_release(&rr2)
 if !(dg2.code == .None && rr2.code == .None && string(fr.result_bytes(&rr2)) == "go" && rr2.used == 2 && nd.starts == 0) {return false}
 // A replaced row is still schema-validated: its unsupported field rejects.
 repl :: `{"format":"noko-plan-1","id":"r","extends":"base","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"bases":[{"id":"base","entryStepId":"s","nodes":[{"id":"n","kind":"agent","model":"x"}],"steps":[{"id":"s","nodeId":"n"}]}]}`
 rp, rd := fp.compile(transmute([]u8)string(repl), nil, context.allocator)
 if !(rp == nil && rd.code == .Unsupported && rd.phase == .Schema) {fmt.eprintln("replaced invalid", rd.code, rd.phase); return false}
 fp.release(&rp)
 // Escape-decoded alias resolves in its own namespace; a second node that
 // decodes to the same ID is a duplicate.
 alias :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"a\u0062","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"ab"}],"transitions":[]}`
 ap, ad2 := fp.compile(transmute([]u8)string(alias), nil, context.allocator)
 if ad2.code != .None {return false}
 defer fp.release(&ap)
 ni, nfound := fp.find_node(&ap, "ab")
 nv, vok := fp.node(&ap, ni)
 if !(nfound && vok && nv.id == "ab") {return false}
 dup_alias :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"ab","kind":"literal","text":"x"},{"id":"a\u0062","kind":"pass"}],"steps":[{"id":"s","nodeId":"ab"}],"transitions":[]}`
 qp, qd := fp.compile(transmute([]u8)string(dup_alias), nil, context.allocator)
 if !(qp == nil && qd.code == .Duplicate_Id && qd.phase == .Resolution) {fmt.eprintln("dup alias", qd.code, qd.phase); return false}
 fp.release(&qp)
 cycle :: `{"format":"noko-plan-1","id":"r","extends":"a","bases":[{"id":"a","extends":"b"},{"id":"b","extends":"a"}]}`
 cp, cd := fp.compile(transmute([]u8)string(cycle), nil, context.allocator)
 if !(cp == nil && cd.code == .Inheritance_Cycle && cd.phase == .Resolution) {fmt.eprintln("inheritance cycle", cd.code, cd.phase); return false}
 fp.release(&cp)
 fam_ext += 1
 return true
}

be32 :: proc(n: int) -> [4]u8 {return {u8(n>>24), u8(n>>16), u8(n>>8), u8(n)}}
sha256_of :: proc(parts: ..[]u8) -> [32]u8 {
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 for part in parts {sha2.update(&ctx, part)}
 out: [32]u8
 sha2.final(&ctx, out[:])
 return out
}

// Two independent front ends (this consumer's own SHA-256 stream and the
// production digests) agree; defaults, overrides, whitespace and grants
// mutate exactly the digests the design assigns to them.
digest_front_ends :: proc() -> bool {
 src :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","parameters":[{"name":"p","type":"text","default":"def"}],"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 src_ws :: `{"format": "noko-plan-1", "id": "r", "entryStepId": "s", "parameters": [{"name": "p", "type": "text", "default": "def"}], "nodes": [{"id": "n", "kind": "literal", "text": {"param": "p"}}], "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}`
 src_mut :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","parameters":[{"name":"p","type":"text","default":"zzz"}],"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 compile_sum :: proc(source: string, bindings: []fp.Binding) -> (fp.Summary, fp.Plan) {
  p, _ := fp.compile(transmute([]u8)source, bindings, context.allocator)
  s, _ := fp.summary(&p)
  return s, p
 }
 owned := make([]u8, len(src))
 defer delete(owned)
 copy(owned, src)
 bound := make([]u8, 3)
 defer delete(bound)
 copy(bound, "def")
 plan_a, da := fp.compile(owned, {{"p", string(bound)}}, context.allocator)
 if da.code != .None {return false}
 sum_a, _ := fp.summary(&plan_a)
 mem.zero_slice(owned)
 mem.zero_slice(bound)
 sum_a2, _ := fp.summary(&plan_a)
 fp.release(&plan_a)
 if sum_a != sum_a2 {return false}
 sum_b, plan_b := compile_sum(string(src), nil)
 defer fp.release(&plan_b)
 sum_c, plan_c := compile_sum(string(src), {{"p", "ovr"}})
 defer fp.release(&plan_c)
 sum_d, plan_d := compile_sum(string(src_ws), nil)
 defer fp.release(&plan_d)
 sum_e, plan_e := compile_sum(string(src_mut), nil)
 defer fp.release(&plan_e)
 want_rev := sha256_of(transmute([]u8)string(src))
 count := be32(1)
 nlen := be32(1); vlen := be32(3)
 want_inst := sha256_of(transmute([]u8)string("noko-instance-1"), want_rev[:], count[:], nlen[:], transmute([]u8)string("p"), vlen[:], transmute([]u8)string("def"))
 if !(sum_a.revision == want_rev && sum_a.instance == want_inst) {return false}
 if !(sum_b.revision == sum_a.revision && sum_b.instance == sum_a.instance) {return false}
 if !(sum_c.revision == sum_a.revision && sum_c.instance != sum_a.instance) {return false}
 if sum_d.revision == sum_a.revision {return false}
 if !(sum_e.revision != sum_a.revision && sum_e.instance != sum_a.instance) {return false}
 // Grants never enter either digest.
 agent_src :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","parameters":[{"name":"p","type":"text","default":"seed"}],"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 gp, gd := fp.compile(transmute([]u8)string(agent_src), nil, context.allocator)
 if gd.code != .None {return false}
 defer fp.release(&gp)
 before, _ := fp.summary(&gp)
 caps := fp.Capabilities{roles={.Compute,.Assistant},agent=true}
 outs: [2][16]u8
 out_len: [2]int
 for model, i in ([?]string{"m1", "m2"}) {
  grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp",model=model}
  reply := transmute([]u8)string("one" if i == 0 else "two")
  scr := Script{mode=3, reply=reply}
  res, diag := local.execute(&gp, caps, fr.Run_Config{run_id=1,max_steps=256,deadline_ms=100,grant=&grant},
   local.Driver{ctx=&scr,now_ms=now,start=local_start,join=local_join}, nil, context.allocator)
  if diag.code != .None || res.code != .None {fr.run_result_release(&res); return false}
  out_len[i] = copy(outs[i][:], fr.result_bytes(&res))
  fr.run_result_release(&res)
 }
 after, _ := fp.summary(&gp)
 if !(before.revision == after.revision && before.instance == after.instance &&
  string(outs[0][:out_len[0]]) == "one" && string(outs[1][:out_len[1]]) == "two") {return false}
 fam_ext += 1
 return true
}

// One immutable plan, two concurrent executions with different grants and
// independent allocators. Both complete through the real runner bridge.
Conc_Ctx :: struct {
 plan: ^fp.Plan, parent: mem.Allocator, run_id: u64, model: string, tag: string,
 code: fr.Code, diag: fp.Code, used: u32,
 out: [64]u8, out_len: int,
 starts, joins: int, prompt_ok: bool, ticket: fr.Ticket,
 reply_buf: [64]u8, mem_ok: bool,
}
conc_start :: proc(ctx: rawptr, slot: ^local.Slot) -> bool {
 c := (^Conc_Ctx)(ctx)
 c.starts += 1
 c.ticket = slot.effect.ticket
 c.prompt_ok = slot.effect.input == "hi seed"
 n := copy(c.reply_buf[:], slot.effect.input)
 n += copy(c.reply_buf[n:], "-")
 n += copy(c.reply_buf[n:], c.tag)
 local.complete(slot, .Ok, c.reply_buf[:n])
 return true
}
conc_join :: proc(ctx: rawptr, slot: ^local.Slot) {(^Conc_Ctx)(ctx).joins += 1}
conc_main :: proc(t: ^thread.Thread) {
 c := (^Conc_Ctx)(t.data)
 track: mem.Tracking_Allocator
 mem.tracking_allocator_init(&track, c.parent)
 context.allocator = mem.tracking_allocator(&track)
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp",model=c.model}
 result, diag := local.execute(c.plan, fp.Capabilities{roles={.Compute,.Assistant},agent=true},
  fr.Run_Config{run_id=c.run_id,max_steps=256,deadline_ms=100,grant=&grant},
  local.Driver{ctx=c,now_ms=now,start=conc_start,join=conc_join}, nil, context.allocator)
 c.code, c.diag, c.used = result.code, diag.code, result.used
 c.out_len = copy(c.out[:], fr.result_bytes(&result))
 fr.run_result_release(&result)
 c.mem_ok = len(track.allocation_map) == 0 && len(track.bad_free_array) == 0
 mem.tracking_allocator_destroy(&track)
}
compare_concurrent :: proc() -> bool {
 source :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"seed"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"},{"id":"a","nodeId":"a","input":{"kind":"prefix","value":"hi "}}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 plan, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if d.code != .None {return false}
 defer fp.release(&plan)
 before, _ := fp.summary(&plan)
 a := Conc_Ctx{plan=&plan, parent=context.allocator, run_id=1, model="m1", tag="one"}
 b := Conc_Ctx{plan=&plan, parent=context.allocator, run_id=2, model="m2", tag="two"}
 ta := thread.create(conc_main); ta.data = &a
 tb := thread.create(conc_main); tb.data = &b
 thread.start(ta); thread.start(tb)
 thread.join(ta); thread.join(tb)
 thread.destroy(ta); thread.destroy(tb)
 after, _ := fp.summary(&plan)
 ok := before.revision == after.revision && before.instance == after.instance &&
  a.mem_ok && b.mem_ok && a.diag == .None && b.diag == .None && a.code == .None && b.code == .None &&
  a.used == 2 && b.used == 2 && a.starts == 1 && b.starts == 1 && a.joins == 1 && b.joins == 1 &&
  a.prompt_ok && b.prompt_ok &&
  string(a.out[:a.out_len]) == "hi seed-one" && string(b.out[:b.out_len]) == "hi seed-two" &&
  a.ticket.serial == 2 && b.ticket.serial == 2 && a.ticket.run_id == 1 && b.ticket.run_id == 2
 if ok {fam_conc += 1}
 return ok
}

// An unknown field on an agent workflow rejects in both compilers before
// any grant is consulted, and executing the resulting zero handle starts
// no driver work.
compare_unknown_grant :: proc() -> bool {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}],"bogus":"canary"}`
 if !compare_rejection(source, .Invalid_Plan, .Unsupported, .Schema, `"bogus"`, 0, 0, false) {return false}
 zero: fp.Plan
 nd := Deferred{prompt_intact=true}
 cfg := fr.Run_Config{run_id=1,max_steps=256,deadline_ms=100}
 res, diag := local.execute(&zero, fp.Capabilities{roles={.Compute,.Assistant},agent=true}, cfg,
  local.Driver{ctx=&nd,now_ms=def_now,start=def_start_local,join=def_join_local}, nil, context.allocator)
 defer fr.run_result_release(&res)
 ok := diag.code == .Internal && nd.starts == 0 && nd.joins == 0
 if ok {fam_preflight += 1}
 return ok
}

run_comparisons :: proc() {
 if !inspect_owned_plan() {fmt.eprintln("owned inspection oracle failed"); os.exit(1)}
 if !compare_inherited_wave() {fmt.eprintln("inherited wave comparison failed"); os.exit(1)}
 fanout :: #load("../../../examples/workflows/fanout.json", string)
 branch :: `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":true}},{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"go"}}]}`
 branch_rev :: `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"go"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":true}}]}`
 fail :: `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"n","kind":"fail"}],"steps":[{"id":"a","nodeId":"n"}],"transitions":[]}`
 escaped :: `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["x","x","a\"b","c\\d","line\nend","/","z","last"],"concurrency":2}}}]}`
 sequential :: `{"steps":[{"nodeId":"l","id":"a"},{"nodeId":"p","id":"w1"},{"nodeId":"p","id":"j1"},{"nodeId":"p","id":"w2"},{"nodeId":"p","id":"j2"}],"nodes":[{"text":"go","kind":"literal","id":"l"},{"kind":"pass","id":"p"}],"entryStepId":"a","id":"r","format":"noko-local-v1","transitions":[{"target":{"fanoutDecl":{"concurrency":1,"items":["one","two"]},"joinStepId":"j1","targetStepId":"w1","kind":"fanout"},"fromStepId":"a"},{"fromStepId":"j1","target":{"kind":"fanout","targetStepId":"w2","joinStepId":"j2","fanoutDecl":{"items":["three"],"concurrency":1}}}]}`
 converged :: `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"},{"id":"d","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"no"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":true}},{"fromStepId":"b","target":{"kind":"local","toStepId":"d"}},{"fromStepId":"c","target":{"kind":"local","toStepId":"d"}}]}`
 join_ordinary :: `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"},{"id":"e","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["left","right"],"concurrency":2}}},{"fromStepId":"j","target":{"kind":"local","toStepId":"e"}}]}`
 agentwave :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"l"},{"id":"w","nodeId":"a"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`
 agent_linear :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 inspect_cases := [?]struct{source: string, nodes, steps, edges, agents: u32}{
  {fanout, 2, 3, 1, 0}, {branch, 2, 3, 2, 0}, {branch_rev, 2, 3, 2, 0}, {fail, 1, 1, 0, 0},
  {escaped, 2, 3, 1, 0}, {sequential, 2, 5, 2, 0}, {converged, 2, 4, 4, 0},
  {join_ordinary, 2, 4, 2, 0}, {agentwave, 3, 3, 1, 1}, {agent_linear, 2, 2, 1, 1},
 }
 for fixture, i in inspect_cases {
  if !inspect_finite(fixture.source, fixture.nodes, fixture.steps, fixture.edges, fixture.agents) {fmt.eprintln("finite inspection failed", i); os.exit(1)}
 }
 for source in ([?]string{fanout,branch,fail}) {
  for budget in ([?]u32{1,2,3,4,256}) {
   if !compare(transmute([]u8)source,budget) {fmt.eprintln("runner comparison failed"); os.exit(1)}
  }
 }
 oracles := [?]struct {source, output: string, used: u32}{
  {fanout, `["left","right"]`, 4}, {branch, "go", 2}, {branch_rev, "go", 2}, {converged, "go", 3},
  {escaped, `["x","x","a\"b","c\\d","line\u000aend","/","z","last"]`, 10},
  {sequential, `["three"]`, 6}, {join_ordinary, `["left","right"]`, 5},
 }
 for fixture, i in oracles {
  if !compare(transmute([]u8)fixture.source,256,fixture.output,fixture.used) {fmt.eprintln("independent runner oracle failed",i); os.exit(1)}
 }
 // Whitespace and case in a pure branch are byte-exact eq comparisons.
 for text in ([?]string{"Green", "green ", " green", "red"}) {
  src := strings.concatenate({`{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"`, text, `"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"green"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":true}}]}`})
  defer delete(src)
  if !compare(transmute([]u8)src, 256, text, 2) {fmt.eprintln("whitespace branch oracle failed", text); os.exit(1)}
 }
 // Maximum joined output: eight 4096-byte control-byte items, each encoded
 // as six-byte escapes, for exactly 196633 bytes on both runners.
 max_item, _ := strings.repeat("\\u0001", 4096)
 defer delete(max_item)
 max_src_b: strings.Builder
 strings.builder_init(&max_src_b, context.allocator)
 defer strings.builder_destroy(&max_src_b)
 strings.write_string(&max_src_b, `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":[`)
 for i in 0..<8 {
  if i > 0 {strings.write_string(&max_src_b, ",")}
  strings.write_string(&max_src_b, "\""); strings.write_string(&max_src_b, max_item); strings.write_string(&max_src_b, "\"")
 }
 strings.write_string(&max_src_b, `],"concurrency":2}}`)
 strings.write_string(&max_src_b, `}]}`)
 max_source := strings.to_string(max_src_b)
 max_want_b: strings.Builder
 strings.builder_init(&max_want_b, context.allocator)
 defer strings.builder_destroy(&max_want_b)
 strings.write_string(&max_want_b, "[")
 for i in 0..<8 {
  if i > 0 {strings.write_string(&max_want_b, ",")}
  strings.write_string(&max_want_b, "\"")
  for _ in 0..<4096 {strings.write_string(&max_want_b, "\\u0001")}
  strings.write_string(&max_want_b, "\"")
 }
 strings.write_string(&max_want_b, "]")
 max_want := strings.to_string(max_want_b)
 if len(max_want) != 196633 {fmt.eprintln("max joined oracle length", len(max_want)); os.exit(1)}
 if !compare(transmute([]u8)max_source, 256, max_want, 10) {fmt.eprintln("maximum joined runner comparison failed"); os.exit(1)}
 boundary :: #load("../tests/issue-boundary-local.json", string)
 if !inspect_finite(boundary, 2, 59, 29, 0) {fmt.eprintln("issue boundary inspection failed"); os.exit(1)}
 for budget in ([?]u32{255, 256}) {
  if !compare(transmute([]u8)boundary, budget) {fmt.eprintln("issue boundary runner comparison failed", budget); os.exit(1)}
 }
 for mode in 0..=2 {
  if !compare_agent(transmute([]u8)string(agent_linear), mode) {fmt.eprintln("agent runner comparison failed", mode); os.exit(1)}
 }
 branch_replies := [?]struct{reply: string, step: u32, output: string}{
  {"green", 2, "b-branch"}, {"Green", 3, "c-branch"}, {"green ", 3, "c-branch"},
  {" green", 3, "c-branch"}, {"green\n", 3, "c-branch"}, {"red", 3, "c-branch"},
 }
 for c in branch_replies {
  if !compare_agent_branch(false, c.reply, c.step, c.output) {fmt.eprintln("agent branch comparison failed", c.reply); os.exit(1)}
 }
 for c in branch_replies[:2] {
  if !compare_agent_branch(true, c.reply, c.step, c.output) {fmt.eprintln("reversed agent branch comparison failed", c.reply); os.exit(1)}
 }
 empty_reply := transmute([]u8)string("")
 blank_reply := transmute([]u8)string(" ")
 nul_reply := transmute([]u8)string("a\x00b")
 bad_utf8 := [2]u8{0xff, 0xfe}
 big_reply := make([]u8, 4097)
 defer delete(big_reply)
 for &b in big_reply {b = 'a'}
 max_reply := make([]u8, 4096)
 defer delete(max_reply)
 for &b in max_reply {b = 'a'}
 invalid_replies := [?]struct{reply: []u8, valid: bool}{
  {empty_reply, false}, {blank_reply, false}, {nul_reply, false}, {bad_utf8[:], false},
  {big_reply, false}, {max_reply, true},
 }
 for c, i in invalid_replies {
  if !compare_agent_invalid(c.reply, c.valid) {fmt.eprintln("agent result validity comparison failed", i); os.exit(1)}
 }
 if !compare_wave_agents(0, -1, .None, 4, `["left","right"]`) {fmt.eprintln("wave order 0,1 failed"); os.exit(1)}
 if !compare_wave_agents(1, -1, .None, 4, `["left","right"]`) {fmt.eprintln("wave order 1,0 failed"); os.exit(1)}
 if !compare_wave_agents(1, 1, .Failed, 3, "") {fmt.eprintln("wave second-child failure failed"); os.exit(1)}
 if !compare_wave_agents(0, 0, .Failed, 3, "") {fmt.eprintln("wave first-child failure failed"); os.exit(1)}
 if !compare_cancel_deadline() {fmt.eprintln("cancel/deadline comparison failed"); os.exit(1)}
 if !compare_preflight() {fmt.eprintln("preflight parity comparison failed"); os.exit(1)}
 if !compare_unknown_grant() {fmt.eprintln("unknown field plus missing grant comparison failed"); os.exit(1)}
 if !compare_projections() {fmt.eprintln("projection comparison failed"); os.exit(1)}
 if !compare_advisory() {fmt.eprintln("advisory comparison failed"); os.exit(1)}
 if !compare_advisory_invalid() {fmt.eprintln("advisory invalid-output comparison failed"); os.exit(1)}
 if !compare_loops() {fmt.eprintln("loop comparison failed"); os.exit(1)}
 if !extension_compile_cases() {fmt.eprintln("extension compile cases failed"); os.exit(1)}
 if !digest_front_ends() {fmt.eprintln("digest front ends failed"); os.exit(1)}
 if !compare_concurrent() {fmt.eprintln("concurrent shared-plan comparison failed"); os.exit(1)}
 invalid := [?]struct {source: string, old: fr.Code, code: fp.Code, phase: fp.Phase, marker: string, occurrence, skip: int, related: bool}{
  {`{`, .Invalid_Json, .Invalid_Json, .Syntax, "", 0, 0, false},
  {`{"format":"noko-local-v1","format":"noko-local-v1"}`, .Invalid_Plan, .Duplicate_Key, .Schema, `"format"`, 1, 0, true},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"missing","nodes":[{"id":"n","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, .Invalid_Plan, .Missing_Entry, .Graph, `"missing"`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"s"}}]}`, .Invalid_Plan, .Cycle, .Graph, `{"id":"s"`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"secret":"canary"}`, .Invalid_Plan, .Unsupported, .Schema, `"secret"`, 0, 0, false},
  {`{"format":"noko-local-v1","secret":"canary","nodes":[}`, .Invalid_Json, .Invalid_Json, .Syntax, `[}`, 0, 1, false},
  {`{"format":"noko-local-v1","id":"r","id":"other"}`, .Invalid_Plan, .Duplicate_Key, .Schema, `"id"`, 1, 0, true},
  {`{"format":"noko-local-v1","for\u006dat":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, .Invalid_Plan, .Duplicate_Key, .Schema, `"for\u006dat"`, 0, 0, true},
  {"{\"format\":\"noko-local-v1\",\"id\":\"r\\", .Invalid_Json, .Invalid_Json, .Syntax, "", 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"go"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":false}}]}`, .Invalid_Plan, .Invalid_Value, .Schema, `false`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["x"],"concurrency":1.5}}}]}`, .Invalid_Plan, .Invalid_Value, .Schema, `1.5`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"t"},{"id":"t","nodeId":"n"}],"transitions":[]}`, .Invalid_Plan, .Missing_Node, .Graph, `"nodeId":"t"`, 0, len(`"nodeId":`), false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"a"}],"transitions":[]}`, .Invalid_Plan, .Invalid_Entry, .Graph, `"entryStepId":"s"`, 0, len(`"entryStepId":`), true},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"w","nodeId":"p"},{"id":"j1","nodeId":"p"},{"id":"j2","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j1","fanoutDecl":{"items":["x"],"concurrency":1}}},{"fromStepId":"j1","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j2","fanoutDecl":{"items":["y"],"concurrency":1}}}]}`, .Invalid_Plan, .Role_Conflict, .Graph, `"targetStepId":"w"`, 1, len(`"targetStepId":`), true},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"l"},{"id":"w1","nodeId":"p"},{"id":"j1","nodeId":"p"},{"id":"e","nodeId":"p"},{"id":"w2","nodeId":"p"},{"id":"j2","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w1","joinStepId":"j1","fanoutDecl":{"items":["x"],"concurrency":1}}},{"fromStepId":"j1","target":{"kind":"local","toStepId":"e","equals":"no"}},{"fromStepId":"j1","target":{"kind":"local","toStepId":"w1","otherwise":true}},{"fromStepId":"e","target":{"kind":"fanout","targetStepId":"w2","joinStepId":"j2","fanoutDecl":{"items":["y"],"concurrency":1}}}]}`, .Invalid_Plan, .Role_Conflict, .Graph, `"toStepId":"w1"`, 0, len(`"toStepId":`), true},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"l"},{"id":"u","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"s"}}]}`, .Invalid_Plan, .Cycle, .Graph, `{"id":"s"`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"u","kind":"agent","model":"canary"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, .Invalid_Plan, .Unsupported, .Schema, `"model"`, 0, 0, false},
  {`{"format":"noko-local-v1","format":"x",}`, .Invalid_Json, .Invalid_Json, .Syntax, `,}`, 0, 1, false},
  {`{"format":"noko-local-v2","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, .Invalid_Plan, .Unsupported, .Schema, `"noko-local-v2"`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"shell","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, .Invalid_Plan, .Unsupported, .Schema, `"shell"`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"go"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":true},"label":"x"}]}`, .Invalid_Plan, .Unsupported, .Schema, `"label"`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"go"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":true,"condition":"x == 1"}}]}`, .Invalid_Plan, .Unsupported, .Schema, `"condition"`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"a","kind":"agent","executable":"/bin/sh"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`, .Invalid_Plan, .Unsupported, .Schema, `"executable"`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"a","kind":"agent","env":{"A":"b"}}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`, .Invalid_Plan, .Unsupported, .Schema, `"env"`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"a","kind":"agent","tools":["Bash"]}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`, .Invalid_Plan, .Unsupported, .Schema, `"tools"`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"go"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"c","equals":"stop"}}]}`, .Invalid_Plan, .Invalid_Guard, .Graph, `"target":{"kind":"local","toStepId":"c"`, 0, len(`"target":`), true},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"nowhere"}}]}`, .Invalid_Plan, .Missing_Target, .Graph, `"nowhere"`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"orphan","nodeId":"p"}],"transitions":[]}`, .Invalid_Plan, .Unreachable, .Graph, `{"id":"orphan"`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"},{"id":"txt","kind":"literal","text":"t"}],"steps":[{"id":"s","nodeId":"l"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"txt"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["x"],"concurrency":1}}}]}`, .Invalid_Plan, .Role_Conflict, .Graph, `{"id":"j"`, 0, 0, true},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["x"],"concurrency":3}}}]}`, .Invalid_Plan, .Invalid_Value, .Schema, `"concurrency":3`, 0, len(`"concurrency":`), false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["a","a","a","a","a","a","a","a","a"],"concurrency":1}}}]}`, .Invalid_Plan, .Count_Limit, .Schema, `"items":[`, 0, len(`"items":["a","a","a","a","a","a","a","a",`), false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x\u0000y"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, .Invalid_Plan, .Invalid_Text, .Schema, `"x\u0000y"`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":null}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, .Invalid_Plan, .Wrong_Type, .Schema, `null`, 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]} x`, .Invalid_Json, .Invalid_Json, .Syntax, ` x`, 0, 1, false},
  {"{\"format\":\"\xff\"}", .Invalid_Json, .Invalid_Json, .Syntax, "\xff", 0, 0, false},
  {``, .Invalid_Json, .Invalid_Json, .Syntax, "", 0, 0, false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"n","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, .Invalid_Plan, .Missing_Entry, .Graph, `"entryStepId":"n"`, 0, len(`"entryStepId":`), false},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"l","nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"p","kind":"pass"}],"steps":[{"id":"l","nodeId":"n"},{"id":"s1","nodeId":"p"},{"id":"s2","nodeId":"p"},{"id":"w1","nodeId":"p"},{"id":"j1","nodeId":"p"},{"id":"w2","nodeId":"p"},{"id":"j2","nodeId":"p"}],"transitions":[{"fromStepId":"l","target":{"kind":"local","toStepId":"s1","equals":"x"}},{"fromStepId":"l","target":{"kind":"local","toStepId":"s2","otherwise":true}},{"fromStepId":"s1","target":{"kind":"fanout","targetStepId":"w1","joinStepId":"j1","fanoutDecl":{"items":["x"],"concurrency":1}}},{"fromStepId":"s2","target":{"kind":"fanout","targetStepId":"w2","joinStepId":"j2","fanoutDecl":{"items":["x"],"concurrency":1}}},{"fromStepId":"j1","target":{"kind":"local","toStepId":"w2"}}]}`, .Invalid_Plan, .Role_Conflict, .Graph, `"toStepId":"w2"`, 0, len(`"toStepId":`), true},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"l","nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"p","kind":"pass"}],"steps":[{"id":"l","nodeId":"n"},{"id":"s1","nodeId":"p"},{"id":"s2","nodeId":"p"},{"id":"w1","nodeId":"p"},{"id":"j1","nodeId":"p"},{"id":"w2","nodeId":"p"},{"id":"j2","nodeId":"p"}],"transitions":[{"fromStepId":"l","target":{"kind":"local","toStepId":"s1","equals":"x"}},{"fromStepId":"l","target":{"kind":"local","toStepId":"s2","otherwise":true}},{"fromStepId":"s1","target":{"kind":"fanout","targetStepId":"w1","joinStepId":"j1","fanoutDecl":{"items":["x"],"concurrency":1}}},{"fromStepId":"s2","target":{"kind":"fanout","targetStepId":"w2","joinStepId":"j2","fanoutDecl":{"items":["x"],"concurrency":1}}},{"fromStepId":"j1","target":{"kind":"local","toStepId":"j2"}}]}`, .Invalid_Plan, .Role_Conflict, .Graph, `"toStepId":"j2"`, 0, len(`"toStepId":`), true},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"l","nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"p","kind":"pass"}],"steps":[{"id":"l","nodeId":"n"},{"id":"s1","nodeId":"p"},{"id":"s2","nodeId":"p"},{"id":"w1","nodeId":"p"},{"id":"j1","nodeId":"p"},{"id":"w2","nodeId":"p"},{"id":"j2","nodeId":"p"}],"transitions":[{"fromStepId":"l","target":{"kind":"local","toStepId":"s1","equals":"x"}},{"fromStepId":"l","target":{"kind":"local","toStepId":"s2","otherwise":true}},{"fromStepId":"s1","target":{"kind":"fanout","targetStepId":"w1","joinStepId":"j1","fanoutDecl":{"items":["x"],"concurrency":1}}},{"fromStepId":"s2","target":{"kind":"fanout","targetStepId":"w2","joinStepId":"j2","fanoutDecl":{"items":["x"],"concurrency":1}}},{"fromStepId":"j1","target":{"kind":"local","toStepId":"w2","equals":"x"}},{"fromStepId":"j1","target":{"kind":"local","toStepId":"s2","otherwise":true}}]}`, .Invalid_Plan, .Role_Conflict, .Graph, `"toStepId":"w2"`, 0, len(`"toStepId":`), true},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"l","nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"p","kind":"pass"}],"steps":[{"id":"l","nodeId":"n"},{"id":"s1","nodeId":"p"},{"id":"s2","nodeId":"p"},{"id":"w1","nodeId":"p"},{"id":"j1","nodeId":"p"},{"id":"w2","nodeId":"p"},{"id":"j2","nodeId":"p"}],"transitions":[{"fromStepId":"l","target":{"kind":"local","toStepId":"s1","equals":"x"}},{"fromStepId":"l","target":{"kind":"local","toStepId":"s2","otherwise":true}},{"fromStepId":"s1","target":{"kind":"fanout","targetStepId":"w1","joinStepId":"j1","fanoutDecl":{"items":["x"],"concurrency":1}}},{"fromStepId":"s2","target":{"kind":"fanout","targetStepId":"w2","joinStepId":"j2","fanoutDecl":{"items":["x"],"concurrency":1}}},{"fromStepId":"j1","target":{"kind":"local","toStepId":"s2","equals":"x"}},{"fromStepId":"j1","target":{"kind":"local","toStepId":"j2","otherwise":true}}]}`, .Invalid_Plan, .Role_Conflict, .Graph, `"toStepId":"j2"`, 0, len(`"toStepId":`), true},
  {`{"format":"noko-local-v1","id":"r","entryStepId":"l","nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"p","kind":"pass"}],"steps":[{"id":"l","nodeId":"n"},{"id":"s1","nodeId":"p"},{"id":"s2","nodeId":"p"},{"id":"w1","nodeId":"p"},{"id":"j1","nodeId":"p"},{"id":"w2","nodeId":"p"},{"id":"j2","nodeId":"p"}],"transitions":[{"fromStepId":"l","target":{"kind":"local","toStepId":"s1","equals":"x"}},{"fromStepId":"l","target":{"kind":"local","toStepId":"s2","otherwise":true}},{"fromStepId":"s1","target":{"kind":"fanout","targetStepId":"w1","joinStepId":"j1","fanoutDecl":{"items":["x"],"concurrency":1}}},{"fromStepId":"s2","target":{"kind":"fanout","targetStepId":"w2","joinStepId":"j2","fanoutDecl":{"items":["x"],"concurrency":1}}},{"fromStepId":"j1","target":{"kind":"local","toStepId":"w2","equals":"x"}},{"fromStepId":"j1","target":{"kind":"local","toStepId":"j2","otherwise":true}}]}`, .Invalid_Plan, .Role_Conflict, .Graph, `"toStepId":"w2"`, 0, len(`"toStepId":`), true},
 }
 for fixture, i in invalid {
  if !compare_rejection(fixture.source, fixture.old, fixture.code, fixture.phase, fixture.marker, fixture.occurrence, fixture.skip, fixture.related) {fmt.eprintln("compiler rejection comparison failed", i); os.exit(1)}
 }
 deep_b: strings.Builder
 strings.builder_init(&deep_b, context.allocator)
 defer strings.builder_destroy(&deep_b)
 strings.write_string(&deep_b, `{"format":"noko-local-v1","id":"r","x":`)
 opens, _ := strings.repeat("[", 65)
 defer delete(opens)
 closes, _ := strings.repeat("]", 65)
 defer delete(closes)
 strings.write_string(&deep_b, opens); strings.write_string(&deep_b, "0"); strings.write_string(&deep_b, closes); strings.write_string(&deep_b, "}!")
 deep := strings.to_string(deep_b)
 if !compare_rejection(deep, .Limit, .Limit, .Syntax, "[", 63, 0, false) {fmt.eprintln("nesting rejection comparison failed"); os.exit(1)}
 big_text, _ := strings.repeat("x", 4097)
 defer delete(big_text)
 big_lit := strings.concatenate({`{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"`, big_text, `"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`})
 defer delete(big_lit)
 if !compare_rejection(big_lit, .Invalid_Plan, .Invalid_Text, .Schema, `"text":"`, 0, len(`"text":`), false) {fmt.eprintln("oversized literal rejection comparison failed"); os.exit(1)}
 opens64, _ := strings.repeat("[", 64)
 defer delete(opens64)
 closes64, _ := strings.repeat("]", 64)
 defer delete(closes64)
 depth64 := strings.concatenate({opens64, closes64})
 defer delete(depth64)
 if !compare_rejection(depth64, .Invalid_Plan, .Wrong_Type, .Schema, "[", 0, 0, false) {fmt.eprintln("depth 64 root rejection comparison failed"); os.exit(1)}
 big_item_src := strings.concatenate({`{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["`, big_text, `"],"concurrency":1}}}]}`, })
 defer delete(big_item_src)
 if !compare_rejection(big_item_src, .Invalid_Plan, .Invalid_Text, .Schema, `"items":["`, 0, len(`"items":[`), false) {fmt.eprintln("oversized item rejection comparison failed"); os.exit(1)}
 // Exact source ceiling runs on both compilers; one byte more is Limit
 // in both, at offset zero with no related location in the new compiler.
 over_src :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 over_data := make([]u8, 1048577)
 defer delete(over_data)
 copy(over_data, over_src)
 for i in len(over_src)..<len(over_data) {over_data[i] = ' '}
 if !compare(transmute([]u8)string(over_data[:1048576]), 256, "x", 1) {fmt.eprintln("exact source ceiling runner comparison failed"); os.exit(1)}
 if !compare_rejection(string(over_data), .Limit, .Limit, .Syntax, `{`, 0, 0, false) {fmt.eprintln("oversize source rejection comparison failed"); os.exit(1)}
 if fam_inspect < 10 || fam_pure < 20 || fam_agent < 10 || fam_wave < 4 || fam_reject < 18 || fam_ext < 5 || fam_preflight < 1 || fam_conc < 1 {
  fmt.eprintln("consumer family counts too low", fam_inspect, fam_pure, fam_agent, fam_wave, fam_reject, fam_ext, fam_preflight, fam_conc)
  os.exit(1)
 }
 fmt.eprintfln("runner comparisons passed: inspect=%d pure=%d agent=%d wave=%d reject=%d ext=%d preflight=%d conc=%d", fam_inspect, fam_pure, fam_agent, fam_wave, fam_reject, fam_ext, fam_preflight, fam_conc)
 fmt.println("runner comparisons including finite issue boundaries, expanded inspection, agent, wave, extension and rejection families passed")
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
