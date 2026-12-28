package main

import "core:fmt"
import "core:time"
import p "../../../odin/agentpolicy"
import "../../../odin/httpturns"

decision_now :: proc(_: rawptr) -> u64 {
 return u64(time.tick_now()._nsec / 1_000_000)
}

Consumer_Control :: struct { mode: string, after_return: bool, cutoff: u64 }

consumer_clock :: proc(ctx: rawptr) -> u64 {
 probe := (^Consumer_Control)(ctx)
 if probe.after_return && probe.mode == "expire" { return probe.cutoff }
 return decision_now(nil)
}

consumer_cancel :: proc(ctx: rawptr) -> bool {
 probe := (^Consumer_Control)(ctx)
 return probe.after_return && probe.mode == "cancel"
}

consumer_revoke :: proc(_: rawptr) -> bool { return false }

consumer_cleanup :: proc(ctx: rawptr) -> bool {
 probe := (^Consumer_Control)(ctx)
 probe.after_return = true
 return probe.mode != "cleanup"
}

run_typed_consumer :: proc(model, base, body, mode: string) {
 ticket := p.Ticket{p.Attempt{1, 9, 2, 3, 4, 5}, 6}
 control := p.Control{ticket = ticket}
 start := decision_now(nil)
 probe := Consumer_Control{mode = mode, cutoff = start + 3000}
 source := p.Decision_Source{
  clock = {ctx = &probe, now_ms = consumer_clock}, cancel = {ctx = &probe, requested = consumer_cancel},
  revoke = {requested = consumer_revoke}, cleanup_ctx = &probe, cleanup = consumer_cleanup,
 }
 bytes := transmute([]u8)body
 b := p.Decision_Binding{
  destination = {.OpenRouter, .Decisions, .Loopback, .Other, "fixture", model,
                 base, fmt.tprintf("%s/alpha/decisions", base), 1},
  ticket = ticket, workspace_id = 7, start_ms = start, expiry_ms = start + 3000,
  control = &control, source = &source, digest = httpturns.decision_digest(bytes),
 }
 limits := p.Limits{3000, 2048, 1024, 4}
 permission := p.Decision_Permission{binding = b, exact_size = u64(len(bytes)), operations = {.Decision}, ceilings = limits}
 route := p.Decision_Route{
  request = {b, u64(len(bytes))}, limits = limits,
  policy = {permit = permission, consent = true, revision = 1, launcher_id = 1, launcher_revision = 1, workspace_revision = 1},
  launcher = {permit = permission, id = 1, revision = 1, restricted = true},
  workspace = {permit = permission, id = 7, revision = 1, launcher_id = 1, isolated = true},
 }
 grant: p.Decision_Grant
 run: p.Decision_Run
 assert(p.decision_issue(&grant, route) == .Ok)
 result, report := httpturns.decision_run(&grant, &run, route, bytes, context.allocator)
 defer httpturns.decision_result_destroy(&result)
 assert(probe.after_return)
 assert(report.receipt.ticket == ticket && report.receipt.engine == .OpenRouter)
 assert(report.receipt.operation == .Decisions && report.receipt.digest == b.digest)
 assert(report.receipt.sends == 1 && report.counts.dials == 1 && report.receipt.possible_write)
 assert(report.receipt.status == 200)
 switch mode {
 case "success":
  assert(report.error == .None && report.receipt.verdict == .Ok && report.receipt.usage.present)
  assert(!report.receipt.unresolved)
 case "cleanup":
  assert(report.error == .Cleanup && report.receipt.verdict == .Cleanup_Failed)
 case "cancel":
  assert(report.error == .Stopped && report.receipt.verdict == .Stopped && report.stop == .Cancelled)
 case "expire":
  assert(report.error == .Stopped && report.receipt.verdict == .Stopped && report.stop == .Timeout)
 case: panic("unexpected consumer mode")
 }
 next: p.Decision_Run
 rejected, again := httpturns.decision_run(&grant, &next, route, bytes, context.allocator)
 defer httpturns.decision_result_destroy(&rejected)
 assert(again.error == .Denied && again.counts.sends == 0 && again.receipt.ticket.serial == 0)
 assert(len(rejected.line) == 0 && next.phase == .Idle)
 if mode == "success" {
  fmt.print(string(result.line))
 } else {
  assert(result.line == nil && !report.receipt.usage.present)
  fmt.println(mode)
 }
}
