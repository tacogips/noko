#+test
#+build darwin
package publicturns

import "core:c"
import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:testing"
import "core:time"
import policy "../agentpolicy"
import "../httpturns"
import pt "../providertransport"
import http "../../vendor/odin-http-client/odin/http"

@(private = "file")
Decision_Fixture :: struct {
 gate: Gate,
 deadline: u64,
 now: u64,
 cancel, revoke: bool,
 cancel_at_read, revoke_on_close, cancel_on_cleanup, cleanup_fault, inspect_fault, no_eof, fail_write: bool,
 credential_fd: posix.FD,
 credential_close_fault: bool,
 credential_reads, credential_closes, cleanups: int,
 dest: pt.Destination,
 opens, reserves, dials, writes, closes, releases, supervises: int,
 target_ok: bool,
 read_at, sent_len: int,
 response: string,
 sent: [8192]u8,
}

// lifetime: the one test below owns the installer and lends its current
// fixture to the synchronous exchange. No worker or native service starts.
@(private = "file")
g_decision_fixture: ^Decision_Fixture

@(private = "file")
fixture_now :: proc(ctx: rawptr) -> u64 { return (^Decision_Fixture)(ctx).now }

@(private = "file")
fixture_cancel :: proc(ctx: rawptr) -> bool { return (^Decision_Fixture)(ctx).cancel }

@(private = "file")
fixture_revoke :: proc(ctx: rawptr) -> bool { return (^Decision_Fixture)(ctx).revoke }

@(private = "file")
fixture_cleanup :: proc(ctx: rawptr) -> bool {
 f := (^Decision_Fixture)(ctx)
 f.cleanups += 1
 if f.cancel_on_cleanup { f.cancel = true }
 if f.credential_fd < 0 { return !f.cleanup_fault }
 fd := f.credential_fd
 f.credential_fd = -1
 f.credential_closes += 1
 return posix.close(fd) == .OK && !f.cleanup_fault
}

@(private = "file")
fixture_stopped :: proc(ctx: rawptr) -> bool {
 ctl := (^httpturns.Public_Control)(ctx)
 return ctl.cancelled(ctl.ctx) || ctl.revoked(ctl.ctx)
}

@(private = "file")
fixture_clock :: proc(ctx: rawptr) -> u64 {
 ctl := (^httpturns.Public_Control)(ctx)
 return ctl.now_ms(ctl.ctx)
}

@(private = "file")
fixture_credential :: proc(ctx: rawptr, buffer: []u8, ctl: httpturns.Public_Control) -> (int, httpturns.Decision_Credential_Status) {
 f := (^Decision_Fixture)(ctx)
 f.credential_reads += 1
 fd := f.credential_fd
 if fd < 0 { return 0, .Io }
 f.credential_fd = -1
 controls := ctl
 n, ok := httpturns.read_credential(c.int(fd), buffer, &controls, fixture_stopped, fixture_clock, ctl.deadline_ms)
 f.credential_closes += 1
 if posix.close(fd) != .OK || f.credential_close_fault { return 0, .Cleanup }
 return n, .Ok if ok else .Io
}

@(private = "file")
decision_fixture_open :: proc(dest: pt.Destination, model: string, ctl: pt.Control, a: mem.Allocator) -> (pt.Handle, pt.Open_Status) {
 f := g_decision_fixture
 f.opens += 1
 f.dest = dest
 if model != "" || ctl.end_ms != i64(f.deadline) || f.credential_closes != 1 { return nil, .Invalid_Control }
 return pt.Handle(rawptr(f)), .Ok
}

@(private = "file")
decision_fixture_reserve :: proc(h: pt.Handle, limits: http.Limits) -> pt.Reserve_Status {
 f := (^Decision_Fixture)(rawptr(h))
 f.reserves += 1
 return .Ok
}

@(private = "file")
decision_fixture_read :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
 f := (^Decision_Fixture)(user)
 if f.read_at == len(f.response) { return 0, .Timeout if f.no_eof else .Eof }
 n := copy(buf[:min(len(buf), 7)], f.response[f.read_at:])
 f.read_at += n
 if f.cancel_at_read && f.read_at >= len(f.response) - 12 { f.cancel = true }
 return n, .Ok
}

@(private = "file")
decision_fixture_write :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
 f := (^Decision_Fixture)(user)
 f.writes += 1
 if f.sent_len + len(buf) > len(f.sent) { return 0, .Error }
 if f.fail_write {
  f.sent_len += copy(f.sent[f.sent_len:], buf[:1])
  return 1, .Error
 }
 f.sent_len += copy(f.sent[f.sent_len:], buf)
 return len(buf), .Ok
}

@(private = "file")
decision_fixture_timeout :: proc(user: rawptr, budget: time.Duration) -> bool {
 return budget > 0
}

@(private = "file")
decision_fixture_close :: proc(user: rawptr) {
 f := (^Decision_Fixture)(user)
 f.closes += 1
 if f.revoke_on_close { f.revoke = true }
}

@(private = "file")
decision_fixture_dial :: proc(user: rawptr, target: ^http.Target, limits: http.Limits) -> (http.Conn, http.Error, http.Phase) {
 f := (^Decision_Fixture)(user)
 f.dials += 1
 f.target_ok = target.tls && target.kind == .Dns && target.port == 443 &&
               target.host == pt.host_of(f.dest) && target.authority == target.host &&
               pt.origin_allowed(f.dest, target.origin, "")
 return {user = user, read = decision_fixture_read, write = decision_fixture_write,
         set_timeout = decision_fixture_timeout, close = decision_fixture_close}, .None, .Handshake
}

@(private = "file")
decision_fixture_dialer :: proc(h: pt.Handle) -> http.Dialer {
 return {user = rawptr(h), dial = decision_fixture_dial}
}

@(private = "file")
decision_fixture_unreserve :: proc(h: pt.Handle) -> bool { return true }

@(private = "file")
decision_fixture_inspect :: proc(h: pt.Handle) -> (pt.Result, bool) {
 f := (^Decision_Fixture)(rawptr(h))
 return {dest = f.dest, dials = u8(f.dials), writes = u32(f.writes),
         possible_write = f.writes != 0}, !f.inspect_fault
}

@(private = "file")
decision_fixture_release :: proc(h: ^pt.Handle) {
 f := (^Decision_Fixture)(rawptr(h^))
 f.releases += 1
 h^ = nil
}

@(private = "file")
decision_fixture_supervise :: proc() -> bool {
 g_decision_fixture.supervises += 1
 return true
}

@(private = "file")
perform_decision_fixture :: proc(d: policy.Decision_Destination, ctl: httpturns.Public_Control,
 req: http.Request, wrapper: httpturns.Decision_Connection_Wrapper, a: mem.Allocator) -> (http.Response, http.Failure, httpturns.Public_End) {
 ops := Ops{decision_fixture_open, decision_fixture_reserve, decision_fixture_dialer, decision_fixture_unreserve,
           decision_fixture_inspect, decision_fixture_release, decision_fixture_supervise}
 return perform_decision_ops(ops, &g_decision_fixture.gate, d, ctl, req, wrapper, a)
}

@(private = "file")
Decision_Case :: enum {
 Unavailable, Success, No_Usage, Empty_Extraction, Reader_Mismatch, Loopback_Entry, Grant_Copy, Body_Digest, Invalid_Schema, Cancel_Invalid,
 Credential_Empty, Credential_Colon, Credential_Large, Credential_Max, Credential_Close, Credential_Revoked,
 Encoded_Limit, Response_Limit, Result_Limit,
 Status_201, Status_302, Status_401, Status_402, Status_429, Status_503,
 Interim, Chunked, Tail, Truncated, No_Eof, Inspection, Partial_Write, Cancel_Read, Revoke_Close, Cancel_Cleanup, Cleanup,
 Alias_Model, Usage_Overflow, Error_Envelope, Reflection, Refusal, Invalid_Span, Span_Alias,
 Request_Model_Mismatch,
}

@(private = "file")
fixture_response :: proc(model: string, dest: pt.Destination, scenario: Decision_Case) -> string {
 if dest == .OpenRouter_Extractions {
  #partial switch scenario {
  case .Invalid_Span:
   return fmt.tprintf(`{{"model":"%s","answers":{{"items":{{"type":"list","value":[],"spans":[]}},"place":{{"type":"text","value":"東京","span":[1,7]}}}},"usage":{{"input_tokens":10,"output_tokens":5}}}}`, model)
  case .Span_Alias:
   return fmt.tprintf(`{{"model":"%s","answers":{{"items":{{"type":"list","value":[],"values":[],"spans":[]}},"place":{{"type":"text","value":"東京","span":[1,3]}}}},"usage":{{"input_tokens":10,"output_tokens":5}}}}`, model)
  case .Empty_Extraction:
   return fmt.tprintf(`{{"model":"%s","answers":{{"items":{{"type":"list","value":[],"spans":[]}},"place":{{"type":"text","value":"","span":[1,1]}}}},"usage":{{"input_tokens":0,"output_tokens":0}}}}`, model)
  }
  return fmt.tprintf(`{{"model":"%s","answers":{{"items":{{"type":"list","values":["😀","unknown"],"spans":[[3,4],null]}},"place":{{"type":"text","value":"東京","span":[1,3]}}}},"usage":{{"input_tokens":10,"output_tokens":5}}}}`, model)
 }
 #partial switch scenario {
 case .Alias_Model:
  return fmt.tprintf(`{{"model":"%s-20260101","answers":{{"answer":{{"type":"noul","noul":0.8}}}},"usage":{{"input_tokens":10,"output_tokens":5}}}}`, model)
 case .Usage_Overflow:
  return fmt.tprintf(`{{"model":"%s","answers":{{"answer":{{"type":"noul","noul":0.8}}}},"usage":{{"input_tokens":18446744073709551615,"output_tokens":1}}}}`, model)
 case .Error_Envelope:
  return fmt.tprintf(`{{"model":"%s","error":{{}},"answers":{{"answer":{{"type":"noul","noul":0.8}}}},"usage":{{"input_tokens":10,"output_tokens":5}}}}`, model)
 case .Reflection:
  return fmt.tprintf(`{{"model":"%s","id":"\u006fffline-fixture-token","answers":{{"answer":{{"type":"noul","noul":0.8}}}},"usage":{{"input_tokens":10,"output_tokens":5}}}}`, model)
 case .Refusal:
  return fmt.tprintf(`{{"model":"%s","answers":{{"answer":{{"type":"refusal"}}}},"usage":{{"input_tokens":10,"output_tokens":5}}}}`, model)
 case .No_Usage:
  return fmt.tprintf(`{{"model":"%s","answers":{{"answer":{{"type":"noul","noul":0.8}}}}}}`, model)
 }
 return fmt.tprintf(`{{"model":"%s","answers":{{"answer":{{"type":"noul","noul":0.8}}}},"usage":{{"input_tokens":10,"output_tokens":5}}}}`, model)
}

@(private = "file")
fixture_status :: proc(scenario: Decision_Case) -> int {
 #partial switch scenario {
 case .Status_201: return 201
 case .Status_302: return 302
 case .Status_401: return 401
 case .Status_402: return 402
 case .Status_429: return 429
 case .Status_503: return 503
 }
 return 200
}

@(private = "file")
FIXTURE_TOKEN :: "offline-fixture-token"

@(private = "file")
fixture_pipe :: proc(t: ^testing.T, f: ^Decision_Fixture, token: string) -> bool {
 fds: [2]posix.FD
 if !testing.expect(t, posix.pipe(&fds) == .OK) { return false }
 f.credential_fd = fds[0]
 wrote := posix.write(fds[1], raw_data(transmute([]u8)token), c.size_t(len(token)))
 closed := posix.close(fds[1])
 return testing.expect(t, wrote == c.ssize_t(len(token)) && closed == .OK)
}

@(private = "file")
Decision_Fail_Allocator :: struct { backing: mem.Allocator, seen, fail_at: int }

@(private = "file")
decision_fixture_allocate :: proc(ctx: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
 old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 f := (^Decision_Fail_Allocator)(ctx)
 if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
  f.seen += 1
  if f.seen == f.fail_at { return nil, .Out_Of_Memory }
 }
 return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
run_public_case :: proc(t: ^testing.T, expected_destination: pt.Destination, scenario: Decision_Case, fail_at := 0) -> int {
 alloc := Decision_Fail_Allocator{backing = context.allocator, fail_at = fail_at}
 a := mem.Allocator{procedure = decision_fixture_allocate, data = &alloc}
 ticket := policy.Ticket{policy.Attempt{run = 1, generation = 9, owner = 1, execution = 1, step = 1, node = 1}, 1}
 control := policy.Control{ticket = ticket}
 f := Decision_Fixture{credential_fd = -1, deadline = 3000, now = 1000, no_eof = scenario == .No_Eof,
                        cancel_at_read = scenario == .Cancel_Read, revoke_on_close = scenario == .Revoke_Close,
                        cancel_on_cleanup = scenario == .Cancel_Cleanup || scenario == .Cancel_Invalid,
                        cleanup_fault = scenario == .Cleanup, inspect_fault = scenario == .Inspection,
                        fail_write = scenario == .Partial_Write, credential_close_fault = scenario == .Credential_Close,
                        revoke = scenario == .Credential_Revoked}
 defer if f.credential_fd >= 0 { testing.expect(t, fixture_cleanup(&f)) }
 token := FIXTURE_TOKEN
 large: [httpturns.MAX_CREDENTIAL_BYTES + 1]u8
 #partial switch scenario {
 case .Credential_Empty: token = ""
 case .Credential_Colon: token = "bad:token"
 case .Credential_Large, .Credential_Max:
  for &octet in large { octet = 'x' }
  token = string(large[:len(large) - int(scenario == .Credential_Max)])
 }
 if !fixture_pipe(t, &f, token) { return 0 }
 source := policy.Decision_Source{
  clock = {ctx = &f, now_ms = fixture_now}, cancel = {ctx = &f, requested = fixture_cancel},
  revoke = {ctx = &f, requested = fixture_revoke}, cleanup_ctx = &f, cleanup = fixture_cleanup,
 }
 model := fmt.tprintf("fixture/model-%d-%d", int(expected_destination), int(scenario))
 // Commit to syntactically valid input even when its model differs from the
 // one independently authorized by policy, launcher and workspace.
 request_model := model
 if scenario == .Request_Model_Mismatch {
  request_model = fmt.tprintf("%s-20260101", model)
 }
 d := policy.Decision_Destination{engine = .OpenRouter, operation = .Decisions, mode = .Public,
      model = model, revision = 1, service = "openrouter", base = "https://openrouter.ai/api",
      target = "https://openrouter.ai/api/alpha/decisions"}
 input := fmt.tprintf(`{{"model":"%s","state":"context","questions":{{"answer":{{"type":"noul","instructions":"classify"}}}}}}`, request_model)
 wire_body := fmt.tprintf(`{{"model":"%s","questions":{{"answer":{{"instructions":"classify","type":"noul"}}}},"state":"context"}}`, model)
 prefix := "openrouter.ai"
 origin := "/api/alpha/decisions"
 #partial switch expected_destination {
 case .TypeSafe_SystemOne:
  d.engine, d.service, d.base, d.target = .TypeSafe, "typesafe", "https://api.typesafe.ai/v1", "https://api.typesafe.ai/v1/systemone"
  prefix, origin = "api.typesafe.ai", "/v1/systemone"
  wire_body = fmt.tprintf(`{{"assets":{{}},%s`, wire_body[1:])
 case .OpenRouter_Extractions:
  d.operation, d.target = .Extractions, "https://openrouter.ai/api/alpha/extractions"
  origin = "/api/alpha/extractions"
  input = fmt.tprintf(`{{"model":"%s","state":"a東京😀","fields":{{"items":{{"type":"list","items":"text"}},"place":{{"type":"text"}}}}}}`, request_model)
  wire_body = input
 case .OpenRouter_Decisions:
 case: testing.expect(t, false, "unexpected fixture row"); return 0
 }
 if scenario == .Invalid_Schema || scenario == .Cancel_Invalid {
  input = fmt.tprintf(`{{"model":"%s","state":"context","sta\u0074e":"duplicate","questions":{{"answer":{{"type":"noul","instructions":"classify"}}}}}}`, model)
 }
 if scenario == .Body_Digest { input = fmt.tprintf("%s ", input) }
 if scenario == .Encoded_Limit {
  // The empty assets object still has to fit the independent serialized cap.
  state: [httpturns.DECISION_INPUT_CAP]u8
  for &octet in state { octet = 's' }
  before := fmt.tprintf(`{{"model":"%s","state":"`, model)
  after := `","questions":{"answer":{"type":"noul","instructions":"classify"}}}`
  input = fmt.tprintf("%s%s%s", before, string(state[:len(state) - len(before) - len(after)]), after)
  testing.expect_value(t, len(input), httpturns.DECISION_INPUT_CAP)
 }
 status := fixture_status(scenario)
 response_body := fixture_response(model, expected_destination, scenario)
 response_size := len(response_body) if scenario != .Response_Limit else 1024 * 1024 + 1
 location := "Location: https://unapproved.invalid/second\r\n" if scenario == .Status_302 else ""
 f.response = fmt.tprintf("HTTP/1.1 %d Fixture\r\nContent-Length: %d\r\n%s\r\n%s", status, response_size, location, response_body)
 #partial switch scenario {
 case .Interim: f.response = fmt.tprintf("HTTP/1.1 100 Continue\r\n\r\n%s", f.response)
 case .Chunked: f.response = fmt.tprintf("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n%x\r\n%s\r\n0\r\n\r\n", len(response_body), response_body)
 case .Tail: f.response = fmt.tprintf("%sHTTP/1.1 200 Extra\r\n\r\n", f.response)
 case .Truncated: f.response = f.response[:len(f.response) - 2]
 }
 authority := policy.Public_Decision_Authority{consent = true, credential_source_id = 3, generation = 9, reader_identity = &f}
 bytes := transmute([]u8)input
 b := policy.Decision_Binding{destination = d, ticket = ticket, workspace_id = 7, start_ms = 1000, expiry_ms = f.deadline,
                              control = &control, source = &source, digest = httpturns.decision_digest(bytes), public_authority = authority}
 limits := policy.Limits{deadline_ms = 2000, stream_bytes = 1024 * 1024, result_bytes = 65536, events = 4096}
 if scenario == .Result_Limit { limits.result_bytes = 32 }
 permit := policy.Decision_Permission{binding = b, exact_size = u64(len(bytes)), operations = {.Decision}, ceilings = limits}
 p := policy.Decision_Policy{permit = permit, consent = true, revision = 1, launcher_id = 1, launcher_revision = 1, workspace_revision = 1}
 l := policy.Decision_Launcher{permit = permit, id = 1, revision = 1, restricted = true}
 w := policy.Decision_Workspace{permit = permit, id = 7, revision = 1, launcher_id = 1, isolated = true}
 req := policy.Decision_Request{binding = b, size = u64(len(bytes))}
 route, reason := policy.resolve_public_decision(req, p, l, w, limits, authority)
 if !testing.expect_value(t, reason, policy.Decision_Reason.None) { return 0 }
 grant: policy.Decision_Grant
 if !testing.expect_value(t, policy.decision_issue_public(&grant, route, authority), policy.Grant_Result.Ok) { return 0 }
 run: policy.Decision_Run
 // A copy is intentionally presented as a different issuer address.
 grant_copy := grant // safety: negative control only; no owned allocation is copied
 supplied_grant := &grant_copy if scenario == .Grant_Copy else &grant
 reader := httpturns.Decision_Credential_Reader{ctx = &f, read = fixture_credential}
 if scenario == .Reader_Mismatch { reader.ctx = &control }
 if scenario == .Body_Digest {
  // Move one space so the body remains valid JSON of the same size.
  bytes = transmute([]u8)fmt.tprintf(" %s", input[:len(input) - 1])
 }
 g_decision_fixture = &f
 defer g_decision_fixture = nil
 result: httpturns.Decision_Result
 report: httpturns.Decision_Report
 if scenario == .Loopback_Entry {
  result, report = httpturns.decision_run(supplied_grant, &run, route, bytes, a)
 } else {
  result, report = httpturns.decision_run_public(supplied_grant, &run, route, bytes, authority, reader, a)
 }
 defer httpturns.decision_result_destroy(&result)
 label := fmt.tprintf("%v/%v", expected_destination, scenario)
 released := f.releases == 1 && f.closes == 1 && f.cleanups == 1 && f.credential_closes == 1
 if fail_at > 0 && alloc.seen >= fail_at {
  testing.expectf(t, result.line == nil && report.error == .Memory &&
                   report.receipt.usage == {} && f.cleanups == 1 && f.credential_closes == 1 &&
                   f.credential_reads <= 1 && f.dials <= 1 && f.closes == f.dials && f.releases == f.opens,
                   "%s allocation %d: %v", label, fail_at, report)
  return alloc.seen
 }
 #partial switch scenario {
 case .Unavailable, .Reader_Mismatch, .Loopback_Entry, .Grant_Copy:
  testing.expectf(t, result.line == nil && grant.state == .Fresh && run.phase == .Idle && f.credential_reads == 0 && f.opens == 0, "%s: %v", label, report)
  return alloc.seen
 case .Body_Digest, .Invalid_Schema, .Cancel_Invalid, .Credential_Revoked, .Request_Model_Mismatch:
  testing.expectf(t, result.line == nil && grant.state == .Spent && f.cleanups == 1 &&
                    f.credential_closes == 1 && f.credential_reads == 0 && f.opens == 0, "%s: %v", label, report)
  if scenario == .Cancel_Invalid { testing.expect_value(t, report.stop, policy.Stop_Cause.Cancelled) }
  if scenario == .Body_Digest { testing.expect_value(t, report.error, httpturns.Decision_Error.Denied) }
  if scenario == .Request_Model_Mismatch {
   testing.expect_value(t, report.error, httpturns.Decision_Error.Invalid_Request)
   testing.expect_value(t, report.counts, httpturns.Counts{})
   testing.expect(t, report.receipt.digest == b.digest && report.receipt.ticket == ticket &&
                     report.receipt.usage == {} && !report.receipt.possible_write)
  }
  return alloc.seen
 case .Encoded_Limit:
  testing.expectf(t, report.error == .Invalid_Request && result.line == nil &&
                   f.credential_reads == 0 && f.opens == 0 && f.cleanups == 1, "%s: %v", label, report)
  return alloc.seen
 case .Credential_Empty, .Credential_Colon, .Credential_Large, .Credential_Close:
  testing.expectf(t, result.line == nil && grant.state == .Spent && f.credential_reads == 1 &&
                    f.credential_closes == 1 && f.cleanups == 1 && f.opens == 0 &&
                    report.receipt.sends == 0 && !report.receipt.possible_write, "%s: %v", label, report)
  return alloc.seen
 }
 testing.expectf(t, released && f.opens == 1 && f.reserves == 1 && f.dials == 1 && f.target_ok &&
                   f.dest == expected_destination && f.credential_reads == 1 &&
                   grant.state == .Spent && report.receipt.sends == 1 && report.receipt.possible_write, "%s: %v", label, report)
 expected_request := fmt.tprintf("POST %s HTTP/1.1\r\nHost: %s\r\nContent-Type: application/json\r\nAuthorization: Bearer %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
                               origin, prefix, token, len(wire_body), wire_body)
 if scenario != .Partial_Write {
  testing.expectf(t, f.writes == 2 && string(f.sent[:f.sent_len]) == expected_request, "%s: exact HTTP request differs", label)
 }
 if scenario == .Success || scenario == .No_Usage || scenario == .Empty_Extraction || scenario == .Credential_Max || scenario == .Chunked {
  expected_answers := `"answer":{"type":"noul","noul":0.8}`
  if expected_destination == .OpenRouter_Extractions {
   expected_answers = `"items":{"type":"list","spans":[[3,4],null],"value":["😀","unknown"]},"place":{"type":"text","span":[1,3],"value":"東京"}`
   if scenario == .Empty_Extraction { expected_answers = `"items":{"type":"list","spans":[],"value":[]},"place":{"type":"text","span":[1,1],"value":""}` }
  }
  usage := `,"usage":{"input_tokens":10,"output_tokens":5}`
  if scenario == .No_Usage { usage = "" }
  if scenario == .Empty_Extraction { usage = `,"usage":{"input_tokens":0,"output_tokens":0}` }
  expect_line := fmt.tprintf("{{\"answers\":{{%s}},\"model\":\"%s\"%s}}\n", expected_answers, model, usage)
  testing.expectf(t, report.error == .None && report.receipt.verdict == .Ok &&
                   !report.receipt.unresolved && report.receipt.usage.present == (scenario != .No_Usage) &&
                   string(result.line) == expect_line, "%s: report=%v projected output differs", label, report)
  return alloc.seen
 }
 testing.expectf(t, result.line == nil && report.error != .None && report.receipt.usage == {}, "%s: %v", label, report)
 if status != 200 {
  testing.expectf(t, report.error == .Status && report.receipt.status == u16(status), "%s: %v", label, report)
 }
 #partial switch scenario {
 case .Interim, .Tail, .Truncated, .No_Eof, .Inspection, .Partial_Write, .Cancel_Read, .Revoke_Close, .Cancel_Cleanup, .Cleanup, .Response_Limit:
  testing.expectf(t, report.receipt.unresolved, "%s: %v", label, report)
 }
 if scenario == .Cancel_Read || scenario == .Cancel_Cleanup { testing.expect_value(t, report.stop, policy.Stop_Cause.Cancelled) }
 if scenario == .Revoke_Close { testing.expect_value(t, report.stop, policy.Stop_Cause.Revoked) }
 if scenario == .Inspection {
  testing.expect_value(t, report.error, httpturns.Decision_Error.Cleanup)
  testing.expect_value(t, f.supervises, 1)
 }
 if scenario == .Refusal { testing.expect(t, report.error == .Refused && report.refusal_len == 0) }
 return alloc.seen
}

@(test)
public_typed_decision_exchange_offline :: proc(t: ^testing.T) {
 if !testing.expect(t, !httpturns.public_decision_installed()) { return }
 run_public_case(t, .OpenRouter_Decisions, .Unavailable)
 if !testing.expect(t, httpturns.install_public_decision(perform_decision_fixture)) { return }
 testing.expect(t, !httpturns.install_public_decision(perform_decision_fixture))
 for scenario in Decision_Case {
  #partial switch scenario {
  case .Unavailable:
  case .Invalid_Span, .Span_Alias, .Empty_Extraction: run_public_case(t, .OpenRouter_Extractions, scenario)
  case .No_Usage, .Encoded_Limit: run_public_case(t, .TypeSafe_SystemOne, scenario)
  case .Request_Model_Mismatch:
   run_public_case(t, .OpenRouter_Decisions, scenario)
   run_public_case(t, .OpenRouter_Extractions, scenario)
   run_public_case(t, .TypeSafe_SystemOne, scenario)
  case: run_public_case(t, .OpenRouter_Decisions, scenario)
  }
 }
 run_public_case(t, .OpenRouter_Extractions, .Success)
 run_public_case(t, .TypeSafe_SystemOne, .Success)
 count := run_public_case(t, .OpenRouter_Decisions, .Success)
 if testing.expect(t, count > 0 && count < 128) {
  for fail_at in 1 ..= count { run_public_case(t, .OpenRouter_Decisions, .Success, fail_at) }
 }
}

@(private = "file")
fixture_identity_wrapper :: proc(ctx: rawptr, conn: http.Conn) -> http.Conn { return conn }

@(private = "file")
fixture_reject_head :: proc(ctx: rawptr, head: ^http.Head) -> http.Decision { return {action = .Reject} }

@(private = "file")
fixture_unexpected_open :: proc(dest: pt.Destination, model: string, ctl: pt.Control, a: mem.Allocator) -> (pt.Handle, pt.Open_Status) {
 f := (^Decision_Fixture)((^Turn)(ctl.ctx).ctl.ctx)
 f.opens += 1
 return nil, .Invalid_Control
}

@(test)
typed_composition_refuses_raw_and_parsed_destination_changes :: proc(t: ^testing.T) {
 for uri in ([?]string{
  "http://openrouter.ai/api/alpha/decisions",
  "https://openrouter.ai:443/api/alpha/decisions",
  "https://user@openrouter.ai/api/alpha/decisions",
  "https://OPENROUTER.ai/api/alpha/decisions",
  "https://openrouter.ai.evil.invalid/api/alpha/decisions",
  "https://openrouter.ai/api/alpha/decisions/",
  "https://openrouter.ai/api/alpha/%64ecisions",
  "https://openrouter.ai/api/alpha/decisions?x=1",
  "https://openrouter.ai/api/alpha/decisions#x",
  "https://openrouter.ai/api/alpha/extractions",
  "https://openrouter.ai/api/v1/chat/completions",
  "https://api.typesafe.ai/v1/systemone",
 }) {
  d := policy.Decision_Destination{mode = .Public, engine = .OpenRouter, operation = .Decisions,
      base = "https://openrouter.ai/api", target = "https://openrouter.ai/api/alpha/decisions"}
  f := Decision_Fixture{now = 1000, deadline = 3000, credential_fd = -1}
  ctl := httpturns.Public_Control{ctx = &f, cancelled = fixture_cancel, revoked = fixture_revoke,
                                 now_ms = fixture_now, deadline_ms = f.deadline}
  wrapper := httpturns.Decision_Connection_Wrapper{ctx = &f, wrap = fixture_identity_wrapper}
  headers := [2]http.Field{{"Content-Type", "application/json"}, {"Authorization", "Bearer offline"}}
  body := [2]u8{'{', '}'}
  req := http.new_request(.POST, uri, headers[:], body[:])
  req.user, req.decide = &f, fixture_reject_head
  req.limits = {max_upload = 2, max_response = 128, max_meta = http.DEFAULT_META_CAP,
                connect = time.Second, request = time.Second, idle = time.Second}
  ops := Ops{open = fixture_unexpected_open}
  resp, fail, end := perform_decision_ops(ops, &f.gate, d, ctl, req, wrapper, context.allocator)
  http.response_destroy(&resp)
  testing.expectf(t, fail.err == .Policy_Denied && end == {} && f.opens == 0, "raw target admitted: %s", uri)
  target, parse_err := http.parse_uri(uri, true)
  if parse_err == .None {
   turn := Turn{ctl = ctl, gate = &f.gate, destination = .OpenRouter_Decisions, wrapper = wrapper,
               inner = {user = &f, dial = decision_fixture_dial}}
   conn, err, _ := turn_dial(&turn, &target, req.limits)
   if conn.close != nil { conn.close(conn.user) }
   testing.expectf(t, err == .Policy_Denied && !turn.dialed && f.dials == 0, "parsed target admitted: %s", uri)
  }
 }
}
