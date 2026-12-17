package local

import "core:testing"
import "core:mem"
import fp ".."
import fr "../../flowrun"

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
 for failure in 1..=5 {
  state := Driver_Test{}
  audit := View_Audit{fail_at=failure}
  allocator := mem.Allocator{procedure=view_audit_allocator,data=&audit}
  result, diag := execute(&p,caps,cfg,Driver{ctx=&state,now_ms=clock,start=test_start,join=test_join},nil,allocator)
  testing.expect(t,diag.code == .Out_Of_Memory || result.code == .Out_Of_Memory)
  testing.expect_value(t,state.starts,0)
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
