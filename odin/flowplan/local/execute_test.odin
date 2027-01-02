#+test
package local

import "core:testing"
import "core:mem"
import "core:fmt"
import "core:strings"
import fp ".."
import fr "../../flowrun"

@(test)
execute_diagnostic_does_not_disclose_grant :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 secret :: "private-sentinel-7391"
 grants := [?]fr.Grant{
  {executable=secret, working_dir="/tmp", home="/tmp"},
  {executable="/bin/test", working_dir=secret, home="/tmp"},
  {executable="/bin/test", working_dir="/tmp", home=secret},
  {executable="/bin/test", working_dir="/tmp", home="/tmp", model="private-sentinel-7391 invalid"},
 }
 buffer: [4096]u8
 for &grant in grants {
  cfg := fr.Run_Config{run_id=1,max_steps=1,deadline_ms=1,grant=&grant}
  result, diagnostic := execute(&p, fp.Capabilities{roles={.Compute}}, cfg, Driver{now_ms=clock}, nil, context.allocator)
  testing.expect_value(t, diagnostic.code, .Usage)
  testing.expect_value(t, diagnostic.phase, .Execution)
  n, ok := fp.format_diagnostic(diagnostic, buffer[:])
  testing.expect(t, ok && !strings.contains(string(buffer[:n]), secret))
  fr.run_result_release(&result)
 }
 caps := fp.Capabilities{roles={.Compute}, dependencies={"private-sentinel-7391 invalid"}}
 cfg := fr.Run_Config{run_id=1,max_steps=1,deadline_ms=1}
 result, diagnostic := execute(&p, caps, cfg, Driver{now_ms=clock}, nil, context.allocator)
 testing.expect_value(t, diagnostic.code, .Invalid_Id)
 testing.expect_value(t, diagnostic.phase, .Admission)
 n, ok := fp.format_diagnostic(diagnostic, buffer[:])
 testing.expect(t, ok && !strings.contains(string(buffer[:n]), secret))
 fr.run_result_release(&result)
 caps.dependencies = {secret, secret}
 result, diagnostic = execute(&p, caps, cfg, Driver{now_ms=clock}, nil, context.allocator)
 testing.expect_value(t, diagnostic.code, .Duplicate_Id)
 testing.expect_value(t, diagnostic.phase, .Admission)
 testing.expect(t, diagnostic.has_related)
 n, ok = fp.format_diagnostic(diagnostic, buffer[:])
 testing.expect(t, ok && !strings.contains(string(buffer[:n]), secret))
 fr.run_result_release(&result)
}

@(private)
counting_clock :: proc(ctx: rawptr) -> u64 {
 count := (^int)(ctx)
 count^ += 1
 return 0
}

// Capability shape must be rejected before any scheduler callback, even when
// the malformed capabilities are unused by this pure workflow.
@(test)
execute_capability_shape_precedence :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 deps: [65]string
 for &dep, i in deps {dep = fmt.tprintf("dep%d", i)}
 calls := 0
 driver := Driver{ctx=&calls, now_ms=counting_clock}
 cfg := fr.Run_Config{run_id=1,max_steps=1,deadline_ms=100}
 caps := fp.Capabilities{roles={.Compute}, dependencies=deps[:64]}
 result, diag := execute(&p, caps, cfg, driver, nil, context.allocator)
 testing.expect_value(t, diag.code, .None)
 testing.expect_value(t, result.code, .None)
 fr.run_result_release(&result)
 calls = 0
 deps[0] = ""
 caps.dependencies = deps[:]
 caps.roles = transmute(fp.Roles)u8(8)
 cases := [?]fp.Code{.Count_Limit, .Invalid_Id, .Duplicate_Id, .Usage}
 for expected, i in cases {
  if i == 1 {caps.dependencies = deps[:64]}
  if i == 2 {deps[0] = "dep1"}
  if i == 3 {deps[0] = "dep0"}
  result, diag = execute(&p, caps, cfg, driver, nil, context.allocator)
  testing.expect_value(t, diag.code, expected)
  testing.expect_value(t, diag.phase, .Admission)
  testing.expect_value(t, calls, 0)
  if expected == .Duplicate_Id {
   testing.expect(t, diag.has_related && diag.at.segments[1].index == 1 && diag.related.segments[1].index == 0)
  }
  fr.run_result_release(&result)
 }
}

// Invalid handles and a missing clock are rejected before any work is issued.
@(test)
execute_handle_and_clock_boundaries :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 cfg := fr.Run_Config{run_id=1,max_steps=1,deadline_ms=1}
 caps := fp.Capabilities{roles={.Compute}}
 result, diag := execute(nil, caps, cfg, Driver{now_ms=clock}, nil, context.allocator)
 testing.expect_value(t, diag.code, .Internal)
 testing.expect_value(t, diag.at.segments[0].field, "plan")
 fr.run_result_release(&result)
 p: fp.Plan
 result, diag = execute(&p, caps, cfg, Driver{now_ms=clock}, nil, context.allocator)
 testing.expect_value(t, diag.code, .Internal)
 testing.expect_value(t, diag.at.segments[0].field, "plan")
 fr.run_result_release(&result)
 p, diag = fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, diag.code == .None) {return}
 result, diag = execute(&p, caps, cfg, {}, nil, context.allocator)
 testing.expect_value(t, diag.code, .Internal)
 testing.expect_value(t, diag.at.segments[0].field, "driver")
 testing.expect_value(t, diag.at.segments[1].field, "now_ms")
 fr.run_result_release(&result)
 grant := fr.Grant{executable="relative",working_dir="/tmp",home="/tmp"}
 cfg.grant = &grant
 result, diag = execute(&p, caps, cfg, Driver{now_ms=clock}, nil, context.allocator)
 testing.expect_value(t, diag.code, .Usage)
 testing.expect_value(t, diag.at.segments[0].field, "grant")
 fr.run_result_release(&result)
 fp.release(&p)
 result, diag = execute(&p, caps, cfg, Driver{now_ms=clock}, nil, context.allocator)
 testing.expect_value(t, diag.code, .Internal)
 testing.expect_value(t, diag.at.segments[0].field, "plan")
 fr.run_result_release(&result)
}

// The reviewed effectiveIssueLimit vectors are observed at compile and at
// the real scheduler boundary, including the caller-before-ceiling order.
@(test)
lean_issue_limit_vectors :: proc(t: ^testing.T) {
 cases := [?]struct {caller, authored, effective: u32, present: bool}{
  {0, 0, 0, false}, {257, 10, 0, true}, {256, 0, 256, false},
  {100, 50, 50, true}, {50, 100, 50, true}, {1, 1, 1, true},
  {10, 0, 0, true}, {10, 257, 0, true},
 }
 for c in cases {
  // An authored ceiling permits a self-loop, so actual issued tickets expose
  // the effective bound. The default-ceiling case uses a finite sink.
  source := `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
  if c.present {
   source = fmt.tprintf("%s%d%s", `{"format":"noko-plan-1","id":"r","entryStepId":"s","maxIssues":`, c.authored, `,"nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"s"}}]}`)
  }
  p, d := fp.compile(transmute([]u8)source, nil, context.allocator)
  if c.present && (c.authored == 0 || c.authored > 256) {
   testing.expect_value(t, d.code, .Invalid_Value)
   testing.expect(t, p == nil)
   continue
  }
  if !testing.expect(t, d.code == .None) {continue}
  cfg := fr.Run_Config{run_id=1, max_steps=c.caller, deadline_ms=100}
  result, diag := execute(&p, fp.Capabilities{roles={.Compute}}, cfg, Driver{now_ms=clock}, nil, context.allocator)
  if c.caller == 0 || c.caller > 256 {
   testing.expect_value(t, diag.code, .Usage)
  } else if c.present {
   testing.expect_value(t, diag.code, .None)
   testing.expect_value(t, result.code, .Step_Limit)
   testing.expect_value(t, result.used, c.effective)
  } else {
   testing.expect_value(t, diag.code, .None)
   testing.expect_value(t, result.code, .None)
   testing.expect_value(t, result.used, u32(1))
  }
  fr.run_result_release(&result)
  fp.release(&p)
 }
}

Driver_Test :: struct {starts, joins: int, prompt_ok: bool}
@(private)
refuse_start :: proc(ctx: rawptr, slot: ^Slot) -> bool {
 return false
}

// Refusal has no matching join, so the coordinator must clear that slot now.
@(test)
refused_start_clears_prompt_and_borrows :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"x"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 b := new(Bridge)
 defer free(b)
 b.plan = &p
 b.driver.start = refuse_start
 job := fr.Job{eff={ticket={step=1}, input="private prompt"}}
 testing.expect(t, !bridge_start(b, &job))
 slot := &b.slots[0]
 testing.expect(t, !slot.used && slot.job == nil && slot.owner == nil)
 testing.expect_value(t, len(slot.effect.input), 0)
 for byte in slot.prompt {if byte != 0 {testing.expect(t, false); break}}
}
@(private)
test_start :: proc(ctx: rawptr, slot: ^Slot) -> bool {
 state := (^Driver_Test)(ctx)
 state.starts += 1
 state.prompt_ok = slot.effect.input == "hi hello"
 complete(slot, .Recoverable, nil)
 return true
}
@(private)
test_join :: proc(ctx: rawptr, slot: ^Slot) {
 state := (^Driver_Test)(ctx)
 state.joins += 1
 state.prompt_ok = state.prompt_ok && slot.effect.input == "hi hello"
}

@(test)
execute_real_runner_and_advisory :: proc(t: ^testing.T) {
 source :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a","input":{"kind":"prefix","value":"hi "},"failurePolicy":{"kind":"advisory","text":"fallback"}},{"id":"end","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"end"}}]}`
 p,d := fp.compile(transmute([]u8)string(source),nil,context.allocator)
 if !testing.expect(t,d.code == .None) {return}
 defer fp.release(&p)
 state := Driver_Test{}
 driver := Driver{ctx=&state, now_ms=clock, start=test_start, join=test_join}
 caps := fp.Capabilities{roles={.Compute,.Assistant},agent=true}
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 cfg := fr.Run_Config{run_id=1,max_steps=10,deadline_ms=100,grant=&grant}
 observations: Observations
 result, diag := execute(&p,caps,cfg,driver,&observations,context.allocator)
 defer fr.run_result_release(&result)
 testing.expect_value(t,diag.code,.None)
 testing.expect_value(t,result.code,.None)
 testing.expect_value(t,string(fr.result_bytes(&result)),"fallback")
 testing.expect_value(t,result.used,3)
 testing.expect(t,state.prompt_ok)
 testing.expect_value(t,state.starts,1)
 testing.expect_value(t,state.joins,1)
 testing.expect_value(t,observations.dispositions[1],.Recoverable)
}

@(test)
execute_allocation_failure_precedes_dispatch :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"x"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 p,d := fp.compile(transmute([]u8)string(source),nil,context.allocator)
 if !testing.expect(t,d.code == .None) {return}
 defer fp.release(&p)
 caps := fp.Capabilities{roles={.Compute,.Assistant},agent=true}
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 cfg := fr.Run_Config{run_id=1,max_steps=10,deadline_ms=100,grant=&grant}
 baseline_state := Driver_Test{}
 baseline := View_Audit{}
 baseline_allocator := mem.Allocator{procedure=view_audit_allocator,data=&baseline}
 completed, baseline_diag := execute(&p,caps,cfg,Driver{ctx=&baseline_state,now_ms=clock,start=test_start,join=test_join},nil,baseline_allocator)
 testing.expect_value(t,baseline_diag.code,.None)
 testing.expect_value(t,completed.code,.Failed)
 testing.expect_value(t,baseline_state.starts,1)
 testing.expect_value(t,baseline_state.joins,1)
 fr.run_result_release(&completed)
 testing.expect_value(t,baseline.live,0)
 if !testing.expect(t,baseline.attempts > 0) {return}
 for failure in 1..=baseline.attempts {
  state := Driver_Test{}
  audit := View_Audit{fail_at=failure}
  allocator := mem.Allocator{procedure=view_audit_allocator,data=&audit}
  result, diag := execute(&p,caps,cfg,Driver{ctx=&state,now_ms=clock,start=test_start,join=test_join},nil,allocator)
  testing.expect(t,diag.code == .Out_Of_Memory || result.code == .Out_Of_Memory)
  testing.expect_value(t,state.starts,0)
  testing.expect_value(t,state.joins,0)
  testing.expect_value(t,len(fr.result_bytes(&result)),0)
  fr.run_result_release(&result)
  testing.expect_value(t,audit.live,0)
 }
}

// The public execution boundary must diagnose earlier faults before authority
// or callback failures and must not dispatch while doing so.
@(test)
execute_preflight_multiple_faults_no_dispatch :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"x"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 state := Driver_Test{}
 driver := Driver{ctx=&state, now_ms=clock, start=test_start, join=test_join}
 cfg := fr.Run_Config{run_id=0, max_steps=0, deadline_ms=0}
 result, diag := execute(&p, {}, cfg, driver, nil, context.allocator)
 testing.expect_value(t, diag.code, .Internal)
 testing.expect_value(t, diag.at.segments[0].field, "run_id")
 fr.run_result_release(&result)
 cfg.run_id = 1
 result, diag = execute(&p, {}, cfg, driver, nil, context.allocator)
 testing.expect_value(t, diag.code, .Usage)
 testing.expect_value(t, diag.at.segments[0].field, "deadline_ms")
 fr.run_result_release(&result)
 cfg.deadline_ms = 1
 result, diag = execute(&p, {}, cfg, driver, nil, context.allocator)
 testing.expect_value(t, diag.code, .Usage)
 testing.expect_value(t, diag.at.segments[0].field, "max_steps")
 fr.run_result_release(&result)
 cfg.max_steps = 1
 result, diag = execute(&p, {}, cfg, driver, nil, context.allocator)
 testing.expect_value(t, diag.code, .Denied)
 fr.run_result_release(&result)
 testing.expect_value(t, state.starts, 0)
 testing.expect_value(t, state.joins, 0)
}

Outcome_Test :: struct {disposition: Disposition, starts, joins: int}
@(private)
outcome_start :: proc(ctx: rawptr, slot: ^Slot) -> bool {
 state := (^Outcome_Test)(ctx)
 state.starts += 1
 complete(slot, state.disposition, nil)
 return true
}
@(private)
outcome_join :: proc(ctx: rawptr, slot: ^Slot) {
 (^Outcome_Test)(ctx).joins += 1
}

// Advisory recovery applies only to recoverable outcomes, never to a stop
// or infrastructure failure. Every started job still reaches physical join.
@(test)
execute_advisory_does_not_mask_terminal_outcomes :: proc(t: ^testing.T) {
 source :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a","failurePolicy":{"kind":"advisory","text":"fallback"}},{"id":"end","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"end"}}]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 cases := [?]struct {disposition: Disposition, code: fr.Code}{
  {.Failed, .Failed}, {.Cancelled, .Cancelled}, {.Timed_Out, .Timeout},
  {.Out_Of_Memory, .Out_Of_Memory}, {.Internal, .Internal},
 }
 caps := fp.Capabilities{roles={.Compute,.Assistant},agent=true}
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 cfg := fr.Run_Config{run_id=1,max_steps=10,deadline_ms=100,grant=&grant}
 for c in cases {
  state := Outcome_Test{disposition=c.disposition}
  observations: Observations
  driver := Driver{ctx=&state,now_ms=clock,start=outcome_start,join=outcome_join}
  result, diag := execute(&p,caps,cfg,driver,&observations,context.allocator)
  testing.expect_value(t,diag.code,.None)
  testing.expect_value(t,result.code,c.code)
  testing.expect_value(t,result.used,2)
  testing.expect_value(t,len(fr.result_bytes(&result)),0)
  testing.expect_value(t,state.starts,1)
  testing.expect_value(t,state.joins,1)
  testing.expect_value(t,observations.dispositions[1],c.disposition)
  fr.run_result_release(&result)
 }
}

Drain_Test :: struct {starts, joins: int, stopped, prompt_intact: bool}
@(private)
drain_start :: proc(ctx: rawptr, slot: ^Slot) -> bool {
 state := (^Drain_Test)(ctx)
 state.starts += 1
 state.prompt_intact = slot.effect.input == "hello"
 return true
}
@(private)
drain_cancelled :: proc(ctx: rawptr) -> bool {return (^Drain_Test)(ctx).starts > 0}
@(private)
already_cancelled :: proc(ctx: rawptr) -> bool {return true}

// A cancellation already visible at the first scheduler boundary must not
// issue even the initial literal or call the agent driver.
@(test)
execute_already_cancelled_never_dispatches :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 state := Drain_Test{}
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 cfg := fr.Run_Config{run_id=1,max_steps=10,deadline_ms=100,grant=&grant}
 driver := Driver{ctx=&state,now_ms=clock,start=drain_start,join=drain_join,cancelled=already_cancelled}
 result, diag := execute(&p,fp.Capabilities{roles={.Compute,.Assistant},agent=true},cfg,driver,nil,context.allocator)
 defer fr.run_result_release(&result)
 testing.expect_value(t,diag.code,.None)
 testing.expect_value(t,result.code,.Cancelled)
 testing.expect_value(t,result.used,0)
 testing.expect_value(t,len(fr.result_bytes(&result)),0)
 testing.expect_value(t,state.starts,0)
 testing.expect_value(t,state.joins,0)
}
@(private)
race_start :: proc(ctx: rawptr, slot: ^Slot) -> bool {
 state := (^Drain_Test)(ctx)
 state.starts += 1
 state.prompt_intact = slot.effect.input == "hello"
 complete(slot, .Ok, transmute([]u8)string("finished"))
 return true
}
@(private)
race_join :: proc(ctx: rawptr, slot: ^Slot) {
 state := (^Drain_Test)(ctx)
 state.joins += 1
 state.prompt_intact = state.prompt_intact && slot.effect.input == "hello"
}

// Cancellation sampled before settlement wins over an already completed job.
@(test)
execute_cancel_wins_over_ready_success :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 state := Drain_Test{}
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 cfg := fr.Run_Config{run_id=1,max_steps=10,deadline_ms=100,grant=&grant}
 driver := Driver{ctx=&state,now_ms=clock,start=race_start,join=race_join,cancelled=drain_cancelled}
 result, diag := execute(&p,fp.Capabilities{roles={.Compute,.Assistant},agent=true},cfg,driver,nil,context.allocator)
 defer fr.run_result_release(&result)
 testing.expect_value(t,diag.code,.None)
 testing.expect_value(t,result.code,.Cancelled)
 testing.expect_value(t,len(fr.result_bytes(&result)),0)
 testing.expect_value(t,state.starts,1)
 testing.expect_value(t,state.joins,1)
 testing.expect(t,state.prompt_intact)
}
@(private)
drain_join :: proc(ctx: rawptr, slot: ^Slot) {
 state := (^Drain_Test)(ctx)
 state.joins += 1
 state.stopped = stop_requested(slot)
 state.prompt_intact = state.prompt_intact && slot.effect.input == "hello"
 complete(slot, .Cancelled, nil)
}

// A cancellation revokes the job before join, but its projected input remains
// borrowed and valid until the physical driver has returned.
@(test)
execute_cancel_drains_borrowed_job :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 state := Drain_Test{}
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 cfg := fr.Run_Config{run_id=1,max_steps=10,deadline_ms=100,grant=&grant}
 driver := Driver{ctx=&state,now_ms=clock,start=drain_start,join=drain_join,cancelled=drain_cancelled}
 result, diag := execute(&p,fp.Capabilities{roles={.Compute,.Assistant},agent=true},cfg,driver,nil,context.allocator)
 defer fr.run_result_release(&result)
 testing.expect_value(t,diag.code,.None)
 testing.expect_value(t,result.code,.Cancelled)
 testing.expect_value(t,len(fr.result_bytes(&result)),0)
 testing.expect_value(t,state.starts,1)
 testing.expect_value(t,state.joins,1)
 testing.expect(t,state.stopped)
 testing.expect(t,state.prompt_intact)
}

Deadline_Test :: struct {now: u64, starts, joins, waits: int, stopped, prompt_intact: bool}
@(private)
deadline_now :: proc(ctx: rawptr) -> u64 {return (^Deadline_Test)(ctx).now}
@(private)
deadline_start :: proc(ctx: rawptr, slot: ^Slot) -> bool {
 state := (^Deadline_Test)(ctx)
 state.starts += 1
 state.prompt_intact = slot.effect.input == "hello"
 return true
}
@(private)
deadline_wait :: proc(ctx: rawptr, ms: u64) {
 state := (^Deadline_Test)(ctx)
 state.waits += 1
 state.now += ms
}
@(private)
deadline_join :: proc(ctx: rawptr, slot: ^Slot) {
 state := (^Deadline_Test)(ctx)
 state.joins += 1
 state.stopped = stop_requested(slot)
 state.prompt_intact = state.prompt_intact && slot.effect.input == "hello"
 // A successful physical completion after expiry cannot replace timeout.
 complete(slot, .Ok, transmute([]u8)string("late"))
}

@(private)
expiry_before_issue_now :: proc(ctx: rawptr) -> u64 {
 state := (^Deadline_Test)(ctx)
 now := state.now
 state.now = 2
 return now
}

// An elapsed budget at the first scheduling check must prevent all issues.
@(test)
execute_expired_deadline_never_dispatches :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 state := Deadline_Test{}
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 cfg := fr.Run_Config{run_id=1,max_steps=10,deadline_ms=2,grant=&grant}
 driver := Driver{ctx=&state,now_ms=expiry_before_issue_now,start=deadline_start,join=deadline_join,wait=deadline_wait}
 result, diag := execute(&p,fp.Capabilities{roles={.Compute,.Assistant},agent=true},cfg,driver,nil,context.allocator)
 defer fr.run_result_release(&result)
 testing.expect_value(t,diag.code,.None)
 testing.expect_value(t,result.code,.Timeout)
 testing.expect_value(t,result.used,0)
 testing.expect_value(t,len(fr.result_bytes(&result)),0)
 testing.expect_value(t,state.starts,0)
 testing.expect_value(t,state.joins,0)
 testing.expect_value(t,state.waits,0)
}

@(test)
execute_deadline_drains_late_success :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 state := Deadline_Test{}
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 cfg := fr.Run_Config{run_id=1,max_steps=10,deadline_ms=2,grant=&grant}
 driver := Driver{ctx=&state,now_ms=deadline_now,start=deadline_start,join=deadline_join,wait=deadline_wait}
 result, diag := execute(&p,fp.Capabilities{roles={.Compute,.Assistant},agent=true},cfg,driver,nil,context.allocator)
 defer fr.run_result_release(&result)
 testing.expect_value(t,diag.code,.None)
 testing.expect_value(t,result.code,.Timeout)
 testing.expect_value(t,len(fr.result_bytes(&result)),0)
 testing.expect_value(t,state.starts,1)
 testing.expect_value(t,state.joins,1)
 testing.expect_value(t,state.waits,1)
 testing.expect(t,state.stopped)
 testing.expect(t,state.prompt_intact)
}

// Authority and grant validation precede callback validation, including for
// an agent that might never be reached. No failed preflight invokes a driver.
@(test)
execute_authority_grant_and_callbacks_order :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"x"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 state := Driver_Test{}
 cfg := fr.Run_Config{run_id=1,max_steps=10,deadline_ms=100}
 driver := Driver{ctx=&state,now_ms=clock}
 caps := fp.Capabilities{roles={.Compute,.Assistant},agent=true}
 result, diag := execute(&p,{},cfg,driver,nil,context.allocator)
 testing.expect_value(t,diag.code,.Denied)
 fr.run_result_release(&result)
 result, diag = execute(&p,caps,cfg,driver,nil,context.allocator)
 testing.expect_value(t,diag.code,.Denied)
 testing.expect_value(t,diag.at.segments[0].field,"grant")
 fr.run_result_release(&result)
 grant := fr.Grant{executable="relative",working_dir="/tmp",home="/tmp"}
 cfg.grant = &grant
 result, diag = execute(&p,caps,cfg,driver,nil,context.allocator)
 testing.expect_value(t,diag.code,.Usage)
 testing.expect_value(t,diag.at.segments[0].field,"grant")
 fr.run_result_release(&result)
 grant.executable = "/bin/test"
 result, diag = execute(&p,caps,cfg,driver,nil,context.allocator)
 testing.expect_value(t,diag.code,.Internal)
 testing.expect_value(t,diag.at.segments[1].field,"start")
 fr.run_result_release(&result)
 driver.start = test_start
 result, diag = execute(&p,caps,cfg,driver,nil,context.allocator)
 testing.expect_value(t,diag.code,.Internal)
 testing.expect_value(t,diag.at.segments[1].field,"join")
 fr.run_result_release(&result)
 testing.expect_value(t,state.starts,0)
 testing.expect_value(t,state.joins,0)
}

// Error data is never forwarded to flowrun, even when it exceeds its text limit.
@(test)
complete_discards_error_payload :: proc(t: ^testing.T) {
 b := new(Bridge)
 defer free(b)
 data: [fr.MAX_TEXT_BYTES + 1]u8
 for &c in data {c = 'x'}
 dispositions := [?]Disposition{.Failed, .Cancelled, .Timed_Out, .Out_Of_Memory, .None, .Internal}
 statuses := [?]fr.Status{.Failed, .Cancelled, .Timed_Out, .Out_Of_Memory, .Internal, .Internal}
 for disposition, i in dispositions {
  for size in ([?]int{1, len(data)}) {
   job: fr.Job
   slot := Slot{job=&job, owner=b, effect={ticket={serial=1}}}
   complete(&slot, disposition, data[:size])
   testing.expect_value(t, job.status, statuses[i])
   testing.expect_value(t, job.n, 0)
   for byte in job.out {if byte != 0 {testing.expect(t, false); break}}
  }
 }
}

@(test)
execute_nil_allocator_reports_oom :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"l"}],"transitions":[]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 result, diag := execute(&p, fp.Capabilities{roles={.Compute}}, fr.Run_Config{run_id=1,max_steps=1,deadline_ms=1}, Driver{now_ms=clock}, nil, {})
 defer fr.run_result_release(&result)
 testing.expect_value(t, diag.code, .Out_Of_Memory)
}

// Twenty-nine finite waves issue 226 workers and 30 ordinary steps.
@(test)
default_ceiling_finite_256_issues :: proc(t: ^testing.T) {
 source := #load("../tests/issue-boundary.json", string)
 p, d := fp.compile(transmute([]u8)source, nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 summary, ok := fp.summary(&p)
 testing.expect(t, ok && !summary.explicit_limit)
 testing.expect_value(t, summary.max_issues, u32(256))
 for budget in ([?]u32{255, 256}) {
  result, diag := execute(&p, fp.Capabilities{roles={.Compute}}, fr.Run_Config{run_id=1,max_steps=budget,deadline_ms=100}, Driver{now_ms=clock}, nil, context.allocator)
  testing.expect_value(t, diag.code, .None)
  if budget == 255 {
   testing.expect_value(t, result.code, .Step_Limit)
  } else {
   testing.expect_value(t, result.code, .None)
   testing.expect_value(t, result.used, u32(256))
  }
  fr.run_result_release(&result)
 }
}

// A result owns its output independently of the plan that produced it.
@(test)
execute_result_survives_plan_release :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"retained output"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 result, diag := execute(&p, fp.Capabilities{roles={.Compute}}, fr.Run_Config{run_id=1,max_steps=1,deadline_ms=100}, Driver{now_ms=clock}, nil, context.allocator)
 defer fr.run_result_release(&result)
 fp.release(&p)
 testing.expect_value(t, diag.code, .None)
 testing.expect_value(t, result.code, .None)
 testing.expect_value(t, string(fr.result_bytes(&result)), "retained output")
}

@(private)
multibyte_start :: proc(ctx: rawptr, slot: ^Slot) -> bool {
 (^bool)(ctx)^ = slot.effect.input == "猫🙂seed"
 complete(slot, .Ok, transmute([]u8)string("done"))
 return true
}
@(private)
multibyte_join :: proc(ctx: rawptr, slot: ^Slot) {}

// The decoded parameter is concatenated as UTF-8 bytes, not characters.
@(test)
execute_multibyte_parameter_prefix :: proc(t: ^testing.T) {
 source :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","parameters":[{"name":"p","type":"text"}],"nodes":[{"id":"n","kind":"literal","text":"seed"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"},{"id":"a","nodeId":"a","input":{"kind":"prefix","value":{"param":"p"}}}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 p, d := fp.compile(transmute([]u8)string(source), {{"p", "猫🙂"}}, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 seen := false
 grant := fr.Grant{executable="/bin/test",working_dir="/tmp",home="/tmp"}
 result, diag := execute(&p, fp.Capabilities{roles={.Compute,.Assistant},agent=true}, fr.Run_Config{run_id=1,max_steps=2,deadline_ms=100,grant=&grant}, Driver{ctx=&seen,now_ms=clock,start=multibyte_start,join=multibyte_join}, nil, context.allocator)
 defer fr.run_result_release(&result)
 testing.expect(t, seen && diag.code == .None && result.code == .None)
 testing.expect_value(t, string(fr.result_bytes(&result)), "done")
 missing :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"a","input":{"kind":"prefix","value":{"param":"absent"}}}]}`
 q, err := fp.compile(transmute([]u8)string(missing), nil, context.allocator)
 defer fp.release(&q)
 testing.expect(t, q == nil && err.code == .Missing_Parameter && err.phase == .Resolution)
}

@(test)
variant_projects_only_the_bound_ordinal :: proc(t: ^testing.T) {
 source :: `{"format":"noko-plan-1","id":"r","entryStepId":"seed",
 "nodes":[{"id":"seed","kind":"literal","text":"seed"},{"id":"a","kind":"agent","promptVariants":{"chosen":{"prompt":"selected"}}}],
 "steps":[{"id":"seed","nodeId":"seed"},{"id":"chosen","nodeId":"a","input":{"kind":"constant","value":"base"}},
 {"id":"alias","nodeId":"a","input":{"kind":"constant","value":"alias"}}],
 "transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"chosen"}},
 {"fromStepId":"chosen","target":{"kind":"local","toStepId":"alias"}}]}`
 plan,d := fp.compile(transmute([]u8)string(source),nil,context.allocator)
 defer fp.release(&plan)
 if !testing.expect(t,d.code == .None) {return}
 selection,found := fp.select_prompt_variant(&plan,1,"chosen")
 if !testing.expect(t,found) {return}
 seen: [2]bool
 start :: proc(ctx: rawptr, slot: ^Slot) -> bool {
  prompts := (^ [2]bool)(ctx)
  switch slot.effect.ticket.step {
  case 1: prompts[0] = slot.effect.input == "selected"
  case 2: prompts[1] = slot.effect.input == "alias"
  case: return false
  }
  complete(slot,.Ok,transmute([]u8)slot.effect.input)
  return true
 }
 join :: proc(ctx: rawptr, slot: ^Slot) {}
 grant := fr.Grant{executable="/fixture",working_dir="/work",home="/home"}
 cfg := fr.Run_Config{run_id=5,max_steps=4,deadline_ms=1000,grant=&grant}
 driver := Driver{ctx=&seen,start=start,join=join,now_ms=no_clock,variant=selection}
 caps := fp.Capabilities{roles={.Compute,.Assistant},agent=true}
 result,reason := execute(&plan,caps,cfg,driver,nil,context.allocator)
 defer fr.run_result_release(&result)
 testing.expect(t,reason.code == .None && result.code == .None && seen == [2]bool{true,true})
 testing.expect_value(t,string(fr.result_bytes(&result)),"alias")
 seen = {}
 refused,why := execute_step(&plan,2,"",caps,cfg,driver,nil,context.allocator)
 defer fr.run_result_release(&refused)
 testing.expect(t,why.code == .Usage && seen == [2]bool{})
}
