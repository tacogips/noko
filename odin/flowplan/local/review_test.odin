#+test
package local

import "core:fmt"
import "core:testing"
import fp ".."
import fr "../../flowrun"

@(private)
review_fixture :: proc(t: ^testing.T, p: ^fp.Plan, limit: u32) -> (roles: [4]fp.Step_Index, ok: bool) {
 source := fmt.tprintf("%s%d%s", `{
 "format":"noko-plan-1","id":"guard","entryStepId":"seed","maxIssues":`, limit, `,
 "nodes":[{"id":"literal","kind":"literal","text":"seed"},
 {"id":"v","kind":"agent"},{"id":"r","kind":"agent"},
 {"id":"x","kind":"agent"},{"id":"a","kind":"agent"}],
 "steps":[{"id":"seed","nodeId":"literal"},
 {"id":"verify","nodeId":"v","input":{"kind":"prefix","value":"v:"}},
 {"id":"review","nodeId":"r"},{"id":"repair","nodeId":"x"},{"id":"accept","nodeId":"a"}],
 "transitions":[
 {"fromStepId":"seed","target":{"kind":"local","toStepId":"verify"}},
 {"fromStepId":"verify","target":{"kind":"local","toStepId":"review"}},
 {"fromStepId":"review","target":{"kind":"local","toStepId":"accept","equals":"different from payload"}},
 {"fromStepId":"review","target":{"kind":"local","toStepId":"repair","otherwise":true}},
 {"fromStepId":"repair","target":{"kind":"local","toStepId":"verify"}}]}`)
 d: fp.Diagnostic
 p^, d = fp.compile(transmute([]u8)source, nil, context.allocator)
 if !testing.expect_value(t, d.code, .None) {
  fmt.eprintf("fixture failed at byte %d: %q", d.at.offset, source)
  return
 }
 for name, i in ([4]string{"verify","review","repair","accept"}) {
  found: bool
  roles[i], found = fp.find_step(p, name)
  if !testing.expect(t, found) {return}
 }
 return roles, true
}

@(private)
Review_Fault :: enum {
 None, Revision, Ticket, Old_Run, Missing_Identity, Missing_Verdict, Verdict, Size, Verify_Fail,
 Accept_Fail, Empty_Fail, Repair_Fail, Cancel_Join, Expire_Join, Lease_Settle, Lease_Spawn, Cancel_Lease, Poll_Timeout, Refused,
}

@(private)
Review_Fake :: struct {
 t: ^testing.T,
 now: u64,
 starts, joins, stops, leases, accept_starts, route_starts: int,
 always_reject, reject_once, cancelled, want_route: bool,
 fault: Review_Fault,
 started: Review_Job,
 last: fr.Review_Identity,
 want_first, executable: string,
}

@(private)
review_fake_driver :: proc(f: ^Review_Fake) -> Review_Driver {
 return {
  ctx=f, device=12, inode=34,
  now_ms=proc(ctx: rawptr) -> u64 {return (^Review_Fake)(ctx).now},
  cancelled=proc(ctx: rawptr) -> bool {return (^Review_Fake)(ctx).cancelled},
  lease=proc(ctx: rawptr, grant: fr.Grant, device, inode: u64) -> bool {
   f := (^Review_Fake)(ctx)
   f.leases += 1
   if f.fault == .Cancel_Lease && f.leases == 2 {f.cancelled = true}
   return device == 12 && inode == 34 && grant.working_dir == "/work" &&
          !(f.fault == .Lease_Settle && f.joins == 1) &&
          !(f.fault == .Lease_Spawn && f.leases == 2)
  },
  start=proc(ctx: rawptr, job: ^Review_Job) -> bool {
   f := (^Review_Fake)(ctx)
   testing.expect_value(f.t, job.grant.executable, f.executable)
   if f.want_route {
    testing.expect_value(f.t, job.grant.route, fr.Grant_Route.Codex)
    testing.expect(f.t, job.grant.effort_medium && job.grant.child_per_dispatch)
    testing.expect_value(f.t, job.grant.model, "fixture-review")
    f.route_starts += 1
   }
   testing.expect_value(f.t, job.id.device, u64(12))
   testing.expect_value(f.t, job.id.inode, u64(34))
   if job.id.ticket.serial == 1 {testing.expect_value(f.t, job.input, f.want_first)}
   f.starts += 1
   f.started = job^
   f.last = job.id
   if job.id.role == .Accept {f.accept_starts += 1}
   return f.fault != .Refused
  },
  poll=proc(ctx: rawptr, job: ^Review_Job) -> bool {return (^Review_Fake)(ctx).fault != .Poll_Timeout},
  stop=proc(ctx: rawptr, job: ^Review_Job) {(^Review_Fake)(ctx).stops += 1},
  join=proc(ctx: rawptr, job: ^Review_Job) -> Review_Completion {
   f := (^Review_Fake)(ctx)
   f.joins += 1
   testing.expect(f.t, job^ == f.started)
   c := Review_Completion{id=job.id, status=.Ok}
   switch job.id.role {
   case .Verify: c.verdict = .Passed
   case .Review: c.verdict = .Rejected if f.always_reject || (f.reject_once && job.id.revision == 0) else .Passed
   case .Repair: c.verdict = .Repaired
   case .Accept: c.verdict = .Accepted
   }
   value := "review-output" if job.id.role == .Review else "output"
   c.n = copy(c.bytes[:], transmute([]u8)value)
   if f.fault == .Verify_Fail && job.id.role == .Verify {c.status = .Failed}
   if (f.fault == .Accept_Fail || f.fault == .Empty_Fail) && job.id.role == .Accept {c.status = .Failed}
   if f.fault == .Empty_Fail && job.id.role == .Accept {c.n = 0; c.verdict = .Invalid}
   if f.fault == .Repair_Fail && job.id.role == .Repair {c.status = .Failed}
   if f.fault == .Revision && job.id.revision > 0 {c.id.revision -= 1}
   if f.fault == .Ticket {c.id.ticket.serial += 1}
   if f.fault == .Missing_Identity {c.id = {}}
   if f.fault == .Old_Run {c.id.ticket.run_id -= 1}
   if f.fault == .Missing_Verdict {c.verdict = .Invalid}
   if f.fault == .Verdict {c.verdict = fr.Review_Verdict(255)}
   if f.fault == .Size {c.n = len(c.bytes)+1}
   if job.id.role == .Accept {
    if f.fault == .Cancel_Join {f.cancelled = true}
    if f.fault == .Expire_Join {f.now = job.deadline_ms}
   }
   return c
  },
  wait=proc(ctx: rawptr, ms: u64) {(^Review_Fake)(ctx).now += ms},
 }
}

@(private)
review_test_caps :: fp.Capabilities{roles={.Compute,.Assistant},agent=true}

@(test)
review_exhaust_pause_and_retry :: proc(t: ^testing.T) {
 pending := [3]fr.Review_Role{.Repair,.Verify,.Review}
 for limit in u32(5)..=7 {
  p: fp.Plan
  roles, ok := review_fixture(t, &p, limit)
  if !ok {continue}
  defer fp.release(&p)
  f := Review_Fake{t=t, always_reject=true, want_first="v:seed", executable="/driver"}
  driver := review_fake_driver(&f)
  g := fr.Grant{executable="/driver",working_dir="/work",home="/home"}
  cfg := fr.Run_Config{run_id=1,max_steps=fr.MAX_BUDGET,deadline_ms=100,grant=&g}
  h, d := review_begin(&p, roles, review_test_caps, cfg, driver, context.allocator)
  if !testing.expect_value(t, d.code, .None) {continue}
  defer review_release(h)
  r := review_advance(h, limit-1)
  testing.expect(t, r.cause == .Paused && r.used == limit-1 && !r.accepted && r.has_pending)
  testing.expect_value(t, review_skip(h).code, .Usage)
  testing.expect_value(t, review_advance(h, 0), r)
  r = review_advance(h, 1)
  testing.expect(t, r.cause == .Step_Limit && r.has_pending && !r.accepted && r.used == limit && r.charges == u64(limit))
  testing.expect_value(t, r.pending, pending[limit-5])
  testing.expect_value(t, review_skip(h).code, .Usage)
  testing.expect_value(t, review_advance(h, 0, true), r)
  testing.expect_value(t, review_retry(h, review_test_caps, cfg, driver).code, .Usage)
  cfg.run_id = 2
  wrong := driver
  wrong.inode += 1
  testing.expect_value(t, review_retry(h, review_test_caps, cfg, wrong).code, .Denied)
  testing.expect_value(t, review_advance(h, 0), r)
  executable := [7]u8{'/','s','e','c','o','n','d'}
  g.executable = string(executable[:])
  f.executable = "/second"
  f.want_first = "review-output" if r.pending == .Repair else "v:seed"
  testing.expect_value(t, review_retry(h, review_test_caps, cfg, driver).code, .None)
  executable[1] = 'X'
  first := review_advance(h, 1)
  testing.expect(t, first.cause == .Paused && first.used == 1 && first.run_id == 2 && first.charges == u64(limit)+1)
  testing.expect_value(t, f.last.role, .Repair if r.pending == .Repair else .Verify)
  testing.expect_value(t, f.last.revision, r.revision)
  r = review_advance(h, fr.MAX_BUDGET)
  testing.expect(t, r.cause == .Step_Limit && !r.accepted && r.used == limit && r.charges == 2*u64(limit))
  testing.expect_value(t, f.starts, int(2*limit))
  testing.expect_value(t, f.joins, f.starts)
  testing.expect_value(t, f.accept_starts, 0)
 }
}

// The review path re-allocates the grant strings per attempt; the profile
// fields (route, effort, child-per-dispatch) must survive that copy.
@(test)
review_attempt_keeps_profile_grant_fields :: proc(t: ^testing.T) {
 p: fp.Plan
 roles, ok := review_fixture(t, &p, 9)
 if !ok {return}
 defer fp.release(&p)
 f := Review_Fake{t=t, want_first="v:seed", executable="/driver", want_route=true}
 driver := review_fake_driver(&f)
 g := fr.Grant{executable="/driver",working_dir="/work",home="/home",model="fixture-review",
               route=.Codex,effort_medium=true,child_per_dispatch=true}
 cfg := fr.Run_Config{run_id=1,max_steps=fr.MAX_BUDGET,deadline_ms=100,grant=&g}
 h, d := review_begin(&p, roles, review_test_caps, cfg, driver, context.allocator)
 if !testing.expect_value(t, d.code, .None) {return}
 defer review_release(h)
 r := review_advance(h, fr.MAX_BUDGET)
 testing.expect(t, r.cause == .Succeeded && r.accepted)
 testing.expect(t, f.route_starts > 0 && f.route_starts == f.starts)
}

@(test)
review_acceptance_uses_final_funded_ticket ::proc(t: ^testing.T) {
 for limit in ([?]u32{3,5,6,7}) {
  p: fp.Plan
  roles, ok := review_fixture(t, &p, 9)
  if !ok {continue}
  defer fp.release(&p)
  f := Review_Fake{t=t, reject_once=limit != 3, want_first="v:seed", executable="/driver"}
  driver := review_fake_driver(&f)
  g := fr.Grant{executable="/driver",working_dir="/work",home="/home"}
  cfg := fr.Run_Config{run_id=1,max_steps=limit,deadline_ms=100,grant=&g}
  h, d := review_begin(&p, roles, review_test_caps, cfg, driver, context.allocator)
  if !testing.expect_value(t, d.code, .None) {continue}
  defer review_release(h)
  r := review_advance(h, fr.MAX_BUDGET)
  if limit == 5 {
   testing.expect(t, r.cause == .Step_Limit && r.pending == .Accept && r.has_pending && !r.accepted)
   testing.expect_value(t, f.accept_starts, 0)
   cfg.run_id = 2
   testing.expect_value(t, review_retry(h, review_test_caps, cfg, driver).code, .None)
   r = review_advance(h, 1)
   testing.expect(t, r.cause == .Paused && r.pending == .Review && r.charges == 6 && r.revision == 1)
   r = review_advance(h, fr.MAX_BUDGET)
   testing.expect_value(t, r.charges, u64(8))
  }
  testing.expect(t, r.cause == .Succeeded && r.accepted && !r.has_pending)
  testing.expect_value(t, r.used, u32(3) if limit == 3 || limit == 5 else u32(6))
  testing.expect_value(t, f.accept_starts, 1)
  testing.expect_value(t, f.joins, f.starts)
 }
}

@(test)
review_rejects_invalid_or_revoked_completion :: proc(t: ^testing.T) {
 p: fp.Plan
 roles, ok := review_fixture(t, &p, 7)
 if !ok {return}
 defer fp.release(&p)
 g := fr.Grant{executable="/driver",working_dir="/work",home="/home"}
 cfg := fr.Run_Config{run_id=1,max_steps=7,deadline_ms=3,grant=&g}
 for fault in ([?]Review_Fault{.Revision,.Ticket,.Old_Run,.Missing_Identity,.Missing_Verdict,.Verdict,.Size,.Verify_Fail,.Cancel_Join,.Expire_Join,.Lease_Settle,.Lease_Spawn,.Cancel_Lease,.Poll_Timeout,.Refused}) {
  f := Review_Fake{t=t, fault=fault, reject_once=fault==.Revision, want_first="v:seed", executable="/driver"}
  h, d := review_begin(&p, roles, review_test_caps, cfg, review_fake_driver(&f), context.allocator)
  if !testing.expect_value(t, d.code, .None) {continue}
  defer review_release(h)
  r := review_advance(h, fr.MAX_BUDGET)
  expected := Review_Cause.Failed
  #partial switch fault {
  case .Cancel_Join, .Cancel_Lease: expected = .Cancelled
  case .Expire_Join, .Poll_Timeout: expected = .Timeout
  case .Lease_Settle, .Lease_Spawn: expected = .Denied
  }
  testing.expect(t, !r.accepted && !r.has_pending)
  testing.expect_value(t, r.cause, expected)
  testing.expect_value(t, f.joins, f.starts-1 if fault==.Refused else f.starts)
  if fault != .Verify_Fail {
   fresh := cfg
   fresh.run_id = 2
   f.cancelled = false
   f.now = 0
   f.fault = .None
   testing.expect_value(t, review_retry(h, review_test_caps, fresh, review_fake_driver(&f)).code, .Usage)
   testing.expect_value(t, review_advance(h, 0), r)
  }
  testing.expect_value(t, f.stops, 1 if fault==.Poll_Timeout else 0)
  testing.expect_value(t, f.starts, 0 if fault == .Lease_Spawn || fault == .Cancel_Lease else int(r.used))
 }
}

@(test)
review_admission_and_convergence :: proc(t: ^testing.T) {
 p: fp.Plan
 roles, ok := review_fixture(t, &p, 7)
 if !ok {return}
 defer fp.release(&p)
 f := Review_Fake{t=t, want_first="v:seed", executable="/driver"}
 driver := review_fake_driver(&f)
 g := fr.Grant{executable="/driver",working_dir="/work",home="/home"}
 cfg := fr.Run_Config{run_id=1,max_steps=7,deadline_ms=10,grant=&g}
 h, d := review_begin(&p, roles, {}, cfg, driver, context.allocator)
 testing.expect(t, h == nil && d.code == .Denied && f.leases == 0)
 incapable := driver
 incapable.poll = nil
 h, d = review_begin(&p, roles, review_test_caps, cfg, incapable, context.allocator)
 testing.expect(t, h == nil && d.code != .None && f.leases == 0)
 wrong := driver
 wrong.device += 1
 h, d = review_begin(&p, roles, review_test_caps, cfg, wrong, context.allocator)
 testing.expect(t, h == nil && d.code == .Denied)
 h, d = review_begin(&p, roles, review_test_caps, cfg, driver, context.allocator)
 if !testing.expect_value(t, d.code, .None) {return}
 defer review_release(h)
 r := review_advance(h, 1)
 testing.expect_value(t, r.cause, .Paused)
 r = review_advance(h, 7, true)
 testing.expect(t, r.cause == .Convergence && r.pending == .Review && r.charges == 1)
 cfg.run_id = 2
 cfg.grant = nil
 testing.expect_value(t, review_retry(h, review_test_caps, cfg, driver).code, .Denied)
 testing.expect_value(t, review_advance(h, 0), r)
 cfg.grant = &g
 testing.expect_value(t, review_retry(h, review_test_caps, cfg, driver).code, .None)
 f.fault = .Old_Run
 r = review_advance(h, 7)
 testing.expect(t, r.cause == .Failed && r.used == 1 && r.charges == 2 && !r.accepted)
}

@(test)
review_pause_retains_deadline_and_cancellation_precedence :: proc(t: ^testing.T) {
 p: fp.Plan
 roles, ok := review_fixture(t, &p, 7)
 if !ok {return}
 defer fp.release(&p)
 g := fr.Grant{executable="/driver",working_dir="/work",home="/home"}
 for cancelled in ([?]bool{false, true}) {
  f := Review_Fake{t=t, want_first="v:seed", executable="/driver"}
  cfg := fr.Run_Config{run_id=1,max_steps=7,deadline_ms=10,grant=&g}
  h, d := review_begin(&p, roles, review_test_caps, cfg, review_fake_driver(&f), context.allocator)
  if !testing.expect_value(t, d.code, .None) {continue}
  defer review_release(h)
  r := review_advance(h, 1)
  testing.expect_value(t, r.cause, .Paused)
  f.now, f.cancelled = 10, cancelled
  r = review_advance(h, 0, true)
  testing.expect_value(t, r.cause, .Cancelled if cancelled else .Timeout)
  testing.expect(t, r.used == 1 && r.charges == 1 && !r.has_pending && !r.accepted && f.starts == 1 && f.joins == 1)
 }
}

@(test)
review_rejects_ordinary_sink_without_dispatch :: proc(t: ^testing.T) {
 source :: `{"format":"noko-plan-1","id":"ordinary","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"ordinary output"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect_value(t, d.code, .None) {return}
 defer fp.release(&p)
 f := Review_Fake{t=t}
 caps := fp.Capabilities{roles={.Compute}}
 cfg := fr.Run_Config{run_id=1, max_steps=1, deadline_ms=10}
 h, rejected := review_begin(&p, {}, caps, cfg, review_fake_driver(&f), context.allocator)
 testing.expect(t, h == nil && rejected.code == .Usage && f.leases == 0 && f.starts == 0)
 review_release(h)
 result, executed := execute(&p, caps, cfg, Driver{now_ms=clock}, nil, context.allocator)
 defer fr.run_result_release(&result)
 testing.expect(t, executed.code == .None && result.term == .Succeeded)
 testing.expect_value(t, string(fr.result_bytes(&result)), "ordinary output")
}

@(test)
review_joined_failure_retry_preserves_input_and_charges :: proc(t: ^testing.T) {
 for fault in ([?]Review_Fault{.Accept_Fail, .Empty_Fail, .Repair_Fail}) {
  p: fp.Plan
  roles, ok := review_fixture(t, &p, 7)
  if !ok {continue}
  defer fp.release(&p)
  f := Review_Fake{t=t, fault=fault, reject_once=fault == .Repair_Fail, want_first="v:seed", executable="/driver"}
  driver := review_fake_driver(&f)
  grant := fr.Grant{executable="/driver",working_dir="/work",home="/home"}
  cfg := fr.Run_Config{run_id=1,max_steps=7,deadline_ms=100,grant=&grant}
  audit := View_Audit{}
  h, d := review_begin(&p, roles, review_test_caps, cfg, driver, {procedure=view_audit_allocator, data=&audit})
  if !testing.expect_value(t, d.code, .None) {continue}
  stopped := review_advance(h, fr.MAX_BUDGET)
  testing.expect(t, stopped.cause == .Failed && !stopped.accepted && stopped.charges == 3)
  testing.expect(t, f.starts == 3 && f.joins == 3 && f.stops == 0)
  cfg.run_id = 2
  bad := driver
  bad.inode += 1
  testing.expect_value(t, review_retry(h, review_test_caps, cfg, bad).code, .Denied)
  testing.expect_value(t, review_advance(h, 0), stopped)
  live := audit.live
  audit.fail_at = audit.attempts + 1
  testing.expect_value(t, review_retry(h, review_test_caps, cfg, driver).code, .Out_Of_Memory)
  testing.expect_value(t, audit.live, live)
  testing.expect_value(t, review_advance(h, 0), stopped)
  audit.fail_at = 0
  f.fault = .None
  f.want_first = "review-output" if fault == .Repair_Fail else "v:seed"
  testing.expect_value(t, review_retry(h, review_test_caps, cfg, driver).code, .None)
  result := review_advance(h, fr.MAX_BUDGET)
  testing.expect(t, result.cause == .Succeeded && result.accepted && result.charges == u64(7) if fault == .Repair_Fail else result.cause == .Succeeded && result.accepted && result.charges == u64(6))
  testing.expect(t, f.starts == f.joins && f.stops == 0)
  review_release(h)
  testing.expect_value(t, audit.live, 0)
 }
}
