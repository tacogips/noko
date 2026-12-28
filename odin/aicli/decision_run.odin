package aicli

import "core:mem"
import policy "../agentpolicy"
import "../httpturns"

@(private)
DECISION_HELP :: `Usage: noko ai decide --authorize-decision --request-stdin --test-loopback
  --provider P --grant-provider P --model M --grant-model M
  --route R --grant-route R --endpoint B --grant-endpoint B
  --workspace-id W --generation G --grant-sha256 H
  [--deadline-ms N] [--revoke-fd FD]

Read one UTF-8 JSON request (up to 65536 bytes); H is its lowercase SHA-256.
P is openrouter (/api, decisions or extractions) or typesafe (/v1, decisions).
B must be an explicit http://127.0.0.1:PORT base for a synthetic provider.
Public HTTPS, credentials, chat and durable workflow decisions are unavailable.
W and G are positive integers. An inherited FD revokes on data or closure.
The deadline covers input and output and is capped at 300000 milliseconds.
Exit 0 returns one JSON line. Discard stdout on every other exit.
`

@(private)
Decision_IO :: struct {
 valid_fd: proc(i32) -> bool,
 revoked: proc(i32) -> bool,
 close_fd: proc(i32) -> bool,
 publish: proc(string, rawptr, proc(rawptr) -> (u64, bool)) -> bool,
}

@(private)
Decision_Live :: struct {
 host: ^Host,
 deadline: policy.Deadline_Sample,
 fd: i32,
 cause: policy.Stop_Cause,
}

@(private)
decision_clock :: proc(ctx: rawptr) -> u64 {
 s := (^Decision_Live)(ctx)
 now := s.host.now_ms(s.host.ctx)
 if _, ok := policy.deadline_remaining(&s.deadline, now); !ok {
  // Every consumer sees a sticky expiry, including after a clock regression.
  return s.deadline.start_ms + s.deadline.budget_ms
 }
 return now
}

@(private)
decision_revoked :: proc(ctx: rawptr) -> bool {
 s := (^Decision_Live)(ctx)
 return s.fd >= 0 && s.host.decision_io.revoked(s.fd)
}

@(private)
decision_cleanup :: proc(ctx: rawptr) -> bool {
 s := (^Decision_Live)(ctx)
 if s.fd < 0 { return true }
 fd := s.fd
 s.fd = -1
 return s.host.decision_io.close_fd(fd)
}

@(private)
decision_cancelled :: proc(ctx: rawptr) -> bool {
 return cancel_requested((^Decision_Live)(ctx).host^)
}

@(private)
decision_poll :: proc(ctx: rawptr) -> (u64, bool) {
 s := (^Decision_Live)(ctx)
 if s.cause != .None { return 0, false }
 now := decision_clock(ctx)
 if decision_revoked(ctx) { s.cause = .Revoked
 } else if decision_cancelled(ctx) { s.cause = .Cancelled
 } else if s.deadline.expired { s.cause = .Timeout }
 return now, s.cause == .None
}

@(private)
decision_diagnostic :: proc(host: Host, code: int, message: string) -> int {
 if host.write != nil { _ = host.write(host.ctx, .Err, message) }
 return code
}

@(private)
decision_stop_exit :: proc(host: Host, stop: policy.Stop_Cause) -> int {
 #partial switch stop {
 case .Revoked, .Permission_Denied: return decision_diagnostic(host, 3, "noko: decision revoked\n")
 case .Cancelled: return decision_diagnostic(host, 130, "noko: cancelled\n")
 case .Timeout: return decision_diagnostic(host, 124, "noko: deadline expired\n")
 case: return decision_diagnostic(host, 1, "noko: decision failed\n")
 }
}

@(private)
execute_decision :: proc(args: []string, host: Host, a: mem.Allocator) -> int {
 target_buf: [2][80]u8
 options, status := parse_decision_args(args, &target_buf)
 switch status {
 case .Execute:
 case .Help:
  return 0 if host.write != nil && host.write(host.ctx, .Out, DECISION_HELP) else 1
 case .Invalid: return decision_diagnostic(host, 2, "noko: invalid decision arguments\n")
 case .Consent: return decision_diagnostic(host, 3, "noko: --authorize-decision is required\n")
 case .Denied: return decision_diagnostic(host, 3, "noko: decision authority mismatch\n")
 case .Unknown_Provider: return decision_diagnostic(host, 2, "noko: unknown decision provider\n")
 case .Unsupported: return decision_diagnostic(host, 2, "noko: unsupported decision destination\n")
 }
 if host.now_ms == nil || host.cancel.requested == nil || host.arm == nil || host.disarm == nil ||
    host.stdin_is_terminal == nil || host.read_stdin == nil || host.decision_io.publish == nil {
  return decision_diagnostic(host, 1, "noko: decision controls unavailable\n")
 }
 if options.fd >= 0 &&
    (host.decision_io.valid_fd == nil || host.decision_io.revoked == nil || host.decision_io.close_fd == nil ||
     !host.decision_io.valid_fd(options.fd)) {
  return decision_diagnostic(host, 2, "noko: invalid revocation descriptor\n")
 }
 host_copy := host
 live := Decision_Live{host = &host_copy, fd = options.fd}
 defer _ = decision_cleanup(&live)
 if host.stdin_is_terminal(host.ctx) { return decision_diagnostic(host, 2, "noko: decision stdin is a terminal\n") }
 if !host.arm(host.ctx) { return decision_diagnostic(host, 1, "noko: decision controls unavailable\n") }
 defer host.disarm(host.ctx)
 start := host.now_ms(host.ctx)
 if start > max(u64) - options.budget { return decision_stop_exit(host, .Timeout) }
 expiry := start + options.budget
 live.deadline = policy.deadline_begin(start, options.budget)

 // The operator grants this invocation. The body supplies no authority.
 attempt := policy.Attempt{run = 1, generation = options.generation, owner = 1,
                           execution = 1, step = 1, node = 1}
 ticket := policy.Ticket{attempt, 1}
 control := policy.Control{ticket = ticket}
 source := policy.Decision_Source{
  clock = {ctx = &live, now_ms = decision_clock}, cancel = {ctx = &live, requested = decision_cancelled},
  revoke = {ctx = &live, requested = decision_revoked}, cleanup_ctx = &live, cleanup = decision_cleanup,
 }
 grant_binding := policy.Decision_Binding{
  destination = options.grant, ticket = ticket, workspace_id = options.workspace,
  start_ms = start, expiry_ms = expiry, control = &control, source = &source, digest = options.digest,
 }
 limits := policy.Limits{deadline_ms = options.budget, stream_bytes = 1048576,
                         result_bytes = 65536, events = 4096}
 permit := policy.Decision_Permission{binding = grant_binding, operations = {.Decision}, ceilings = limits}
 p := policy.Decision_Policy{permit = permit, consent = true, revision = 1, launcher_id = 1,
                             launcher_revision = 1, workspace_revision = 1}
 l := policy.Decision_Launcher{permit = permit, id = 1, revision = 1, restricted = true}
 w := policy.Decision_Workspace{permit = permit, id = options.workspace, revision = 1, launcher_id = 1, isolated = true}
 body, err := make([]u8, httpturns.DECISION_INPUT_CAP + 1, a)
 if err != nil { return decision_diagnostic(host, 1, "noko: decision allocation failed\n") }
 defer {
  _ = mem.zero_explicit(raw_data(body), len(body))
  delete(body, a)
 }
 count := 0
 for {
  if _, ok := decision_poll(&live); !ok { return decision_stop_exit(host, live.cause) }
  n, read := host.read_stdin(host.ctx, body[count:], expiry)
  if _, ok := decision_poll(&live); !ok { return decision_stop_exit(host, live.cause) }
  if read == .Eof { break }
  if read == .Again { continue }
  if read != .Data || n <= 0 || n > len(body) - count {
   return decision_diagnostic(host, 1, "noko: reading decision stdin failed\n")
  }
  count += n
  if count > httpturns.DECISION_INPUT_CAP {
   return decision_diagnostic(host, 2, "noko: decision request too large\n")
  }
 }
 if count == 0 { return decision_diagnostic(host, 2, "noko: empty decision request\n") }
 binding := grant_binding
 binding.destination = options.request
 binding.digest = httpturns.decision_digest(body[:count])
 if binding.digest != options.digest {
  return decision_diagnostic(host, 3, "noko: decision authority mismatch\n")
 }
 // The exact byte count joins the independently supplied commitment only
 // after those bytes have matched it. No decoded field contributes authority.
 p.permit.exact_size = u64(count)
 l.permit.exact_size = u64(count)
 w.permit.exact_size = u64(count)
 request := policy.Decision_Request{binding = binding, size = u64(count)}
 route, reason := policy.resolve_decision(request, p, l, w, limits)
 if reason != .None { return decision_diagnostic(host, 3, "noko: decision authority mismatch\n") }
 grant: policy.Decision_Grant
 run: policy.Decision_Run
 if policy.decision_issue(&grant, route) != .Ok { return decision_diagnostic(host, 3, "noko: decision authority mismatch\n") }
 answer, report := httpturns.decision_run(&grant, &run, route, body[:count], a)
 defer httpturns.decision_result_destroy(&answer)
 if report.error != .None { return report_decision_error(host, report) }
 if !host.decision_io.publish(string(answer.line), &live, decision_poll) {
  if live.cause != .None { return decision_stop_exit(host, live.cause) }
  return decision_diagnostic(host, 1, "noko: writing decision result failed\n")
 }
 return 0
}

@(private)
report_decision_error :: proc(host: Host, value: httpturns.Decision_Report) -> int {
 report := value
 switch report.error {
 case .Invalid_Request: return decision_diagnostic(host, 2, "noko: invalid decision request\n")
 case .Denied: return decision_diagnostic(host, 3, "noko: decision authority mismatch\n")
 case .Stopped: return decision_stop_exit(host, report.stop)
 case .Memory: return decision_diagnostic(host, 1, "noko: decision allocation failed\n")
 case .Cleanup: return decision_diagnostic(host, 1, "noko: decision cleanup failed\n")
 case .Refused:
  buf: [74]u8
  if report.refusal_len == 0 { return decision_diagnostic(host, 1, "noko: decision refused\n") }
  n := copy(buf[:], "refused: ")
  n += copy(buf[n:], report.refusal[:report.refusal_len])
  buf[n] = '\n'
  return decision_diagnostic(host, 1, string(buf[:n+1]))
 case .Status:
  switch report.receipt.status {
  case 401: return decision_diagnostic(host, 1, "noko: provider unauthorized (401)\n")
  case 402: return decision_diagnostic(host, 1, "insufficient credits\n")
  case 429: return decision_diagnostic(host, 1, "noko: provider rate limited (429)\n")
  case 500 ..= 599: return decision_diagnostic(host, 1, "noko: provider server error\n")
  case: return decision_diagnostic(host, 1, "noko: unexpected provider status\n")
  }
 case .Invalid, .None, .Protocol: return decision_diagnostic(host, 1, "noko: invalid decision response\n")
 }
 return 1
}
