package main

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:time"
import p "../../../odin/agentpolicy"
import "../../../odin/httpturns"

decision_now :: proc(_: rawptr) -> u64 {
 return u64(time.tick_now()._nsec / 1_000_000)
}

Consumer_Control :: struct {
 mode: string,
 cleanups, clock_reads: int,
 start, cutoff: u64,
 control: ^p.Control,
 run: ^p.Decision_Run,
 expiry_seen: bool,
}

consumer_clock :: proc(ctx: rawptr) -> u64 {
 probe := (^Consumer_Control)(ctx)
 probe.clock_reads += 1
 if probe.mode == "send-expiry" && probe.run.sent && !probe.expiry_seen {
  probe.expiry_seen = true
  return probe.cutoff
 }
 if probe.clock_reads == 2 && probe.mode == "transient-clock" { return probe.start - 1 }
 if probe.cleanups != 0 && probe.mode == "expire" { return probe.cutoff }
 if probe.cleanups != 0 && probe.mode == "backwards" { return probe.start - 1 }
 return decision_now(nil)
}

consumer_cancel :: proc(ctx: rawptr) -> bool {
 probe := (^Consumer_Control)(ctx)
 return probe.cleanups != 0 && probe.mode == "cancel"
}

consumer_revoke :: proc(ctx: rawptr) -> bool {
 probe := (^Consumer_Control)(ctx)
 return probe.clock_reads == 2 && probe.mode == "transient-revoke"
}

consumer_cleanup :: proc(ctx: rawptr) -> bool {
 probe := (^Consumer_Control)(ctx)
 probe.cleanups += 1
 if probe.mode == "revoke" { p.control_revoke(probe.control) }
 return probe.mode != "cleanup"
}

Consumer_Allocation :: struct { backing: mem.Allocator, seen, fail_at: int }

consumer_allocate :: proc(ctx: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                          old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 probe := (^Consumer_Allocation)(ctx)
 if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
  probe.seen += 1
  if probe.seen == probe.fail_at { return nil, .Out_Of_Memory }
 }
 return probe.backing.procedure(probe.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

assert_typed_denial :: proc(grant: ^p.Decision_Grant, route: p.Decision_Route, body: []u8) {
 run: p.Decision_Run
 result, report := httpturns.decision_run(grant, &run, route, body, context.allocator)
 defer httpturns.decision_result_destroy(&result)
 assert(result.line == nil && report.error == .Denied && report.counts == {} && report.receipt == {})
 assert(grant.state == .Fresh && run.phase == .Idle)
}

run_typed_consumer :: proc(model, base, body, mode, route_name, fail_arg: string) {
 ticket := p.Ticket{p.Attempt{1, 9, 2, 3, 4, 5}, 6}
 control := p.Control{ticket = ticket}
 start := decision_now(nil)
 run: p.Decision_Run
 probe := Consumer_Control{mode = mode, start = start, cutoff = start + 3000, control = &control, run = &run}
 engine := p.Decision_Provider.OpenRouter
 operation := p.Decision_Operation.Decisions
 switch route_name {
 case "decisions":
 case "systemone": engine = .TypeSafe
 case "extractions": operation = .Extractions
 case: panic("unknown test route")
 }
 _, suffix := p.decision_paths(engine, operation)
 source := p.Decision_Source{
  clock = {ctx = &probe, now_ms = consumer_clock}, cancel = {ctx = &probe, requested = consumer_cancel},
  revoke = {ctx = &probe, requested = consumer_revoke}, cleanup_ctx = &probe, cleanup = consumer_cleanup,
 }
 bytes := transmute([]u8)body
 b := p.Decision_Binding{
  destination = {engine, operation, .Loopback, .Other, "fixture", model,
                 base, fmt.tprintf("%s%s", base, suffix), 1},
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
 assert(p.decision_issue(&grant, route) == .Ok)
 fail_at, valid := strconv.parse_int(fail_arg)
 assert(valid)
 if mode == "success" && fail_at == 0 {
  copied := grant
  assert_typed_denial(&copied, route, bytes)
  for mutation in 0 ..< 6 {
   changed := route
   switch mutation {
   case 0: changed.workspace.permit.binding.destination.engine = .Unspecified
   case 1: changed.launcher.permit.operations = {}
   case 2: changed.request.binding.ticket.attempt.generation += 1
   case 3: changed.request.binding.destination.target = base
   case 4: changed.request.binding.destination.family = .Perplexity
   case 5:
    modified := fmt.tprintf("%s ", body[1:])
    assert_typed_denial(&grant, route, transmute([]u8)modified)
    continue
   }
   assert_typed_denial(&grant, changed, bytes)
  }
  assert(probe.cleanups == 0)
 }
 track: mem.Tracking_Allocator
 mem.tracking_allocator_init(&track, context.allocator)
 defer mem.tracking_allocator_destroy(&track)
 allocation := Consumer_Allocation{mem.tracking_allocator(&track), 0, fail_at}
 a := mem.Allocator{consumer_allocate, &allocation}
 result, report := httpturns.decision_run(&grant, &run, route, bytes, a)
 attempt_allocations := allocation.seen
 if fail_at > 0 {
  assert(allocation.seen >= fail_at, fmt.tprintf("saw %d allocations, report %v and %v", allocation.seen, report.error, report.counts))
  assert(result.line == nil && !report.receipt.usage.present)
  if mode == "cancel" && probe.cleanups != 0 {
   assert(report.error == .Stopped && report.stop == .Cancelled && report.receipt.verdict == .Stopped)
  } else {
   assert(report.error == .Memory)
  }
  if grant.state == .Spent {
   assert(probe.cleanups == 1 && report.receipt.ticket == ticket && run.phase == .Done)
   assert(report.receipt.sends <= 1 && report.counts.dials <= 1)
  } else {
   assert(grant.state == .Fresh && run.phase == .Idle && probe.cleanups == 0)
   assert(report.counts == {} && report.receipt == {})
  }
  fmt.println(allocation.seen, report.receipt.sends, report.counts.dials)
 } else {
  assert(probe.cleanups == 1 && grant.state == .Spent && run.phase == .Done)
  assert(report.receipt.ticket == ticket && report.receipt.engine == engine)
  assert(report.receipt.operation == operation && report.receipt.digest == b.digest)
  pre_send := mode == "transient-clock" || mode == "transient-revoke"
  if pre_send || mode == "send-expiry" {
   sends := u32(0) if pre_send else 1
   assert(run.charged && report.receipt.sends == sends && report.counts == {sends = int(sends)})
   assert(!report.receipt.possible_write && report.receipt.status == 0 && !report.receipt.unresolved)
  } else {
   assert(report.receipt.sends == 1 && report.counts.dials == 1 && report.receipt.possible_write)
   if mode == "status" {
    assert(report.receipt.status == 201 && report.error == .Status)
   } else {
    assert(report.receipt.status == 200)
   }
  }
  switch mode {
  case "success", "measure-success":
   assert(report.error == .None && report.receipt.verdict == .Ok)
   assert(report.receipt.usage == {present = true, input_tokens = 3, output_tokens = 1,
                                  has_cost = true, has_is_byok = true})
   assert(!report.receipt.unresolved)
  case "cleanup":
   assert(report.error == .Cleanup && report.receipt.verdict == .Cleanup_Failed)
  case "cancel":
   assert(report.error == .Stopped && report.receipt.verdict == .Stopped && report.stop == .Cancelled)
  case "expire", "backwards", "transient-clock", "send-expiry":
   assert(report.error == .Stopped && report.receipt.verdict == .Stopped && report.stop == .Timeout)
  case "revoke", "transient-revoke":
   assert(report.error == .Stopped && report.receipt.verdict == .Stopped && report.stop == .Revoked)
  case "refused":
   assert(report.error == .Refused && report.receipt.verdict == .Refused)
   assert(string(report.refusal[:report.refusal_len]) == "answer")
   assert(report.receipt.unresolved == (engine == .TypeSafe))
  case "truncated":
   assert(report.error == .Protocol && report.receipt.unresolved)
  case "status":
  case: panic("unexpected consumer mode")
  }
  next: p.Decision_Run
  rejected, again := httpturns.decision_run(&grant, &next, route, bytes, a)
  httpturns.decision_result_destroy(&rejected)
  assert(again.error == .Denied && again.counts == {} && again.receipt == {} && probe.cleanups == 1)
  assert(len(rejected.line) == 0 && next.phase == .Idle)
  if mode == "success" {
   fmt.print(string(result.line))
  } else if mode == "measure-success" {
   fmt.println(attempt_allocations)
  } else {
   assert(result.line == nil && !report.receipt.usage.present)
   fmt.println(mode, attempt_allocations)
  }
 }
 httpturns.decision_result_destroy(&result)
 httpturns.decision_result_destroy(&result)
 assert(track.current_memory_allocated == 0 && len(track.allocation_map) == 0)
}
