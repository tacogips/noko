package main

import q "../../../vendor/raven/quint-odin"
import fr ".."
import "core:mem"

Retirement_Action :: struct {
 op, verdict, status: string,
 ticket, attempt, revision: u64,
 joined, authority, admission: bool,
}
Retirement_Expected :: struct {
 attempt, revision, total: u64,
 used, limit, serial, ticket: u32,
 pending, cause: string,
 verified, approved, accepted, gateLive, schedulerLive, eligible: bool,
}

decode_retirement_action :: proc(row: q.Record, a: mem.Allocator) -> (x: Retirement_Action, err: q.Decode_Error) {
 q.require_exact_fields(row, {"st", "inp"}) or_return
 r := q.expect_record(q.field_value(row, "inp")) or_return
 q.require_exact_fields(r, {"op", "ticket", "attempt", "revision", "verdict", "status", "joined", "authority", "admission"}) or_return
 x.op = q.expect_string(q.field_value(r, "op")) or_return
 x.ticket = q.expect_int(q.field_value(r, "ticket"), u64) or_return
 x.attempt = q.expect_int(q.field_value(r, "attempt"), u64) or_return
 x.revision = q.expect_int(q.field_value(r, "revision"), u64) or_return
 x.verdict = q.expect_string(q.field_value(r, "verdict")) or_return
 x.status = q.expect_string(q.field_value(r, "status")) or_return
 x.joined = q.expect_bool(q.field_value(r, "joined")) or_return
 x.authority = q.expect_bool(q.field_value(r, "authority")) or_return
 x.admission = q.expect_bool(q.field_value(r, "admission")) or_return
 return x, nil
}

decode_retirement_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Retirement_Expected, err: q.Decode_Error) {
 r := q.expect_record(q.field_value(row, "st")) or_return
 q.require_exact_fields(r, {"attempt", "revision", "used", "total", "limit", "pending", "verified", "approved", "accepted", "cause", "gateLive", "schedulerLive", "serial", "ticket", "eligible"}) or_return
 e.attempt = q.expect_int(q.field_value(r, "attempt"), u64) or_return
 e.revision = q.expect_int(q.field_value(r, "revision"), u64) or_return
 e.total = q.expect_int(q.field_value(r, "total"), u64) or_return
 e.used = q.expect_int(q.field_value(r, "used"), u32) or_return
 e.limit = q.expect_int(q.field_value(r, "limit"), u32) or_return
 e.serial = q.expect_int(q.field_value(r, "serial"), u32) or_return
 e.ticket = q.expect_int(q.field_value(r, "ticket"), u32) or_return
 e.pending = q.expect_string(q.field_value(r, "pending")) or_return
 e.cause = q.expect_string(q.field_value(r, "cause")) or_return
 e.verified = q.expect_bool(q.field_value(r, "verified")) or_return
 e.approved = q.expect_bool(q.field_value(r, "approved")) or_return
 e.accepted = q.expect_bool(q.field_value(r, "accepted")) or_return
 e.gateLive = q.expect_bool(q.field_value(r, "gateLive")) or_return
 e.schedulerLive = q.expect_bool(q.field_value(r, "schedulerLive")) or_return
 e.eligible = q.expect_bool(q.field_value(r, "eligible")) or_return
 return e, nil
}
retirement_init :: proc(s: ^State, x: Retirement_Action) -> bool {
 if x.op != "init" { return false }
 s^ = {}
 return fr.review_bind(&s.gate, {0, 1, 2, 3}) && start(s, 1, 6)
}
retirement_cause :: proc(c: string) -> fr.Term {
 switch c {
 case "failed": return .Failed
 case "cancelled": return .Cancelled
 case "timeout": return .Timeout
 case "internal": return .Internal
 case "oom": return .Out_Of_Memory
 }
 return .None
}
retirement_step :: proc(s: ^State, x: Retirement_Action) -> bool {
 g, m := &s.gate, &s.sched
 switch x.op {
 case "issue":
  _, ok := fr.review_issue(g, m, g.pending)
  if ok { s.total += 1 }
 case "complete":
  if g.live && x.joined && x.authority && x.ticket <= u64(max(u32)) {
   t := g.ticket
   t.serial = u32(x.ticket); t.run_id = x.attempt
   v, ok := verdict(x.verdict)
   if ok { _ = fr.review_settle(g, m, t, g.pending, x.revision, role_verdict(g.pending, v)) }
  }
 case "revoke":
  c := retirement_cause(x.verdict)
  if g.live && m.live_n > 0 && c != .None { fr.sched_stop(m, c) }
 case "retire":
  if g.live && x.ticket <= u64(max(u32)) {
   t := g.ticket
   t.serial = u32(x.ticket); t.run_id = x.attempt
   _ = fr.review_fail(g, m, t, retirement_cause(x.status), x.joined && x.authority)
  }
 case "retry":
  if x.admission && x.authority && fr.review_retry_allowed(g, m, false) {
   if m.run_id == max(u64) { return false }
   next, ok := fr.review_restart(g)
   if !ok { return false }
   id, limit := m.run_id + 1, m.limit
   g^ = next
   return start(s, id, limit)
  }
 case: return false
 }
 return true
}
retirement_compare :: proc(s: ^State, e: Retirement_Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
 g, m := &s.gate, &s.sched
 pending := "unexpected"
 switch g.pending {
 case .Verify: pending = "verify"
 case .Review: pending = "review"
 case .Repair: pending = "repair"
 case .Accept: pending = "accept"
 }
 if g.accepted { pending = "done" }
 cause := ""
 switch m.cause {
 case .None:
 case .Succeeded: cause = "complete"
 case .Step_Limit: cause = "exhausted"
 case .Failed: cause = "failed"
 case .Cancelled: cause = "cancelled"
 case .Timeout: cause = "timeout"
 case .Internal: cause = "internal"
 case .Out_Of_Memory: cause = "oom"
 }
 ticket: u32
 if g.live { ticket = g.ticket.serial }
 ok := q.check_field(diffs, "attempt", e.attempt, m.run_id)
 ok = q.check_field(diffs, "revision", e.revision, g.revision) && ok
 ok = q.check_field(diffs, "used", e.used, m.used) && ok
 ok = q.check_field(diffs, "total", e.total, s.total) && ok
 ok = q.check_field(diffs, "limit", e.limit, m.limit) && ok
 ok = q.check_field(diffs, "serial", e.serial, m.used) && ok
 ok = q.check_field(diffs, "ticket", e.ticket, ticket) && ok
 ok = q.check_field(diffs, "pending", e.pending, pending) && ok
 ok = q.check_field(diffs, "cause", e.cause, cause) && ok
 ok = q.check_field(diffs, "verified", e.verified, g.verified) && ok
 ok = q.check_field(diffs, "approved", e.approved, g.approved) && ok
 ok = q.check_field(diffs, "accepted", e.accepted, g.accepted) && ok
 ok = q.check_field(diffs, "gateLive", e.gateLive, g.live) && ok
 ok = q.check_field(diffs, "schedulerLive", e.schedulerLive, m.live_n > 0) && ok
 ok = q.check_field(diffs, "eligible", e.eligible, g.retry_eligible) && ok
 return ok
}
retirement_name :: proc(x: Retirement_Action) -> string { return x.op }
