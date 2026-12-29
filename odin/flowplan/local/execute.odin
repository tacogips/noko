package local

import "core:mem"
import fp ".."
import fr "../../flowrun"

// A driver borrows each slot, its prompt and ticket until its join returns.
Disposition :: enum u8 {None, Ok, Recoverable, Failed, Cancelled, Timed_Out, Out_Of_Memory, Internal}
Observations :: struct {dispositions: [fr.MAX_BUDGET]Disposition}
Driver :: struct {
 ctx: rawptr,
 start: proc(rawptr, ^Slot) -> bool,
 join: proc(rawptr, ^Slot),
 wait: proc(rawptr, u64),
 now_ms: proc(rawptr) -> u64,
 cancelled: proc(rawptr) -> bool,
 variant: fp.Prompt_Variant,
}
Slot :: struct {
 effect: fr.Effect,
 job: ^fr.Job,
 owner: ^Bridge,
 prompt: [fr.MAX_JOINED_BYTES]u8,
 used: bool,
}
@(private)
Bridge :: struct {
 plan: ^fp.Plan,
 driver: Driver,
 observations: ^Observations,
 slots: [fr.MAX_CONCURRENCY]Slot,
}

// A started driver calls complete exactly once. Its status records the driver
// disposition; the runner separately decides whether settlement is accepted.
complete :: proc(slot: ^Slot, disposition: Disposition, data: []u8) {
 if slot == nil || slot.job == nil || slot.owner == nil {return}
 b := slot.owner
 serial := slot.effect.ticket.serial
 if serial == 0 || serial > fr.MAX_BUDGET {fr.job_complete(slot.job, .Internal, nil); return}
 if b.observations != nil {b.observations.dispositions[serial-1] = disposition}
 status := fr.Status.Internal
 payload: []u8
 switch disposition {
 case .Ok: status = .Ok; payload = data
 case .Recoverable:
  recovery, d := fp.recover(b.plan, fp.Step_Index(slot.effect.ticket.step), .Recoverable)
  if d.code == .None && recovery.recovered {status = .Ok; payload = transmute([]u8)recovery.text; slot.job.recovery = true} else {status = .Failed; payload = nil}
 case .Failed: status = .Failed
 case .Cancelled: status = .Cancelled
 case .Timed_Out: status = .Timed_Out
 case .Out_Of_Memory: status = .Out_Of_Memory
 case .None, .Internal: status = .Internal
 }
 fr.job_complete(slot.job, status, payload)
}

stop_requested :: proc(slot: ^Slot) -> bool {return slot == nil || slot.job == nil || fr.job_stop_requested(slot.job)}
remaining :: proc(slot: ^Slot) -> (u64, bool) {
 if slot == nil || slot.job == nil {return 0, false}
 return fr.runner_remaining(slot.job.owner)
}

@(private)
variant_applies :: proc(plan: ^fp.Plan, selected: fp.Prompt_Variant, only: Maybe(fp.Step_Index) = nil) -> bool {
 if selected.choice == 0 {return selected == {}}
 if ordinal, isolated := only.?; isolated && selected.step != ordinal {return false}
 st, found := fp.step(plan,selected.step)
 if !found {return false}
 node, exists := fp.node(plan,st.node)
 if !exists {return false}
 _, ok := fp.variant_prompt(plan,selected,selected.step,node.id)
 return ok
}

@(private)
bridge_start :: proc(ctx: rawptr, job: ^fr.Job) -> bool {
 b := (^Bridge)(ctx)
 for &slot in b.slots {
  if slot.used {continue}
  ordinal := fp.Step_Index(job.eff.ticket.step)
  projected: fp.Projected_Input
  if b.driver.variant.choice != 0 && b.driver.variant.step == ordinal {
   prompt, ok := fp.variant_prompt(b.plan, b.driver.variant, ordinal, job.eff.node_id)
   if !ok || job.eff.kind != .Agent {return false}
   projected.first = prompt
  } else {
   base, d := fp.project(b.plan, ordinal, job.eff.input)
   if d.code != .None {return false}
   projected = base
  }
  if len(projected.first) + len(projected.second) > len(slot.prompt) {return false}
  n := copy(slot.prompt[:], transmute([]u8)projected.first)
  n += copy(slot.prompt[n:], transmute([]u8)projected.second)
  slot.effect, slot.job, slot.owner, slot.used = job.eff, job, b, true
  slot.effect.input = string(slot.prompt[:n])
  if !b.driver.start(b.driver.ctx, &slot) {
   // A refused start has no physical join to clear the borrowed prompt.
   mem.zero_explicit(raw_data(slot.prompt[:]), len(slot.prompt))
   slot = {}
   return false
  }
  return true
 }
 return false
}
@(private)
bridge_join :: proc(ctx: rawptr, job: ^fr.Job) {
 b := (^Bridge)(ctx)
 for &slot in b.slots {
  if slot.used && slot.job == job {
   b.driver.join(b.driver.ctx, &slot)
   mem.zero_explicit(raw_data(slot.prompt[:]), len(slot.prompt))
   slot = {}
   return
  }
 }
}
@(private)
bridge_now :: proc(ctx: rawptr) -> u64 {b := (^Bridge)(ctx); return b.driver.now_ms(b.driver.ctx)}
@(private)
bridge_wait :: proc(ctx: rawptr, ms: u64) {b := (^Bridge)(ctx); b.driver.wait(b.driver.ctx, ms)}
@(private)
bridge_cancelled :: proc(ctx: rawptr) -> bool {b := (^Bridge)(ctx); return b.driver.cancelled(b.driver.ctx)}

execute :: proc(p: ^fp.Plan, caps: fp.Capabilities, cfg: fr.Run_Config, driver: Driver, observations: ^Observations, a: mem.Allocator) -> (fr.Run_Result, fp.Diagnostic) {
 return execute_body(p, caps, cfg, driver, observations, a, false)
}

// Explicit opt in for checked window plans. Same body, bridge, prompt
// projection, recovery and driver as execute. A plan without a tagged source
// behaves exactly like execute. execute itself never accepts a tagged source.
execute_windows :: proc(p: ^fp.Plan, caps: fp.Capabilities, cfg: fr.Run_Config, driver: Driver, observations: ^Observations, a: mem.Allocator) -> (fr.Run_Result, fp.Diagnostic) {
 return execute_body(p, caps, cfg, driver, observations, a, true)
}

@(private)
execute_body :: proc(p: ^fp.Plan, caps: fp.Capabilities, cfg: fr.Run_Config, driver: Driver, observations: ^Observations, a: mem.Allocator, windows: bool) -> (fr.Run_Result, fp.Diagnostic) {
 if observations != nil {observations^ = {}}
 // Preserve the reviewed order without invoking any callbacks.
 check := fr.Host{now_ms=driver.now_ms}
 if driver.start != nil {check.start = bridge_start}
 if driver.join != nil {check.join = bridge_join}
 d := preflight(p, caps, cfg, check)
 if d.code != .None {return {}, d}
 if !variant_applies(p,driver.variant) {return {}, {code=.Usage,phase=.Execution}}
 if a.procedure == nil {return {}, {code=.Out_Of_Memory, phase=.Execution}}
 v, code := make_view(p, a, windows)
 if code != .None {return {}, {code=code, phase=.Execution}}
 defer release_view(&v)
 table: Window_Table
 set: fr.Window_Set
 defer release_window_table(&table)
 if windows {
  table, code = make_window_table(p, &v, a)
  if code != .None {return {}, {code=code, phase=.Execution}}
  if !window_paired(&table, &v) {return {}, {code=.Internal, phase=.Execution}}
  set = window_set(&table)
 }
 b, err := new(Bridge, a)
 if err != nil {return {}, {code=.Out_Of_Memory, phase=.Execution}}
 defer {mem.zero_explicit(b, size_of(Bridge)); free(b, a)}
 b.plan, b.driver, b.observations = p, driver, observations
 host := fr.Host{ctx=b, now_ms=bridge_now, start=bridge_start, join=bridge_join}
 if driver.wait != nil {host.wait = bridge_wait}
 if driver.cancelled != nil {host.cancelled = bridge_cancelled}
 s, _ := fp.summary(p)
 effective := cfg
 effective.max_steps = min(cfg.max_steps, s.max_issues)
 v.plan.admitted = true
 if windows {return fr.run_windows(v.plan, &set, effective, host, a), {}}
 return fr.run(v.plan, effective, host, a), {}
}
