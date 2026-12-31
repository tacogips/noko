package httpturns

import "core:time"
import policy "../agentpolicy"
import httpturn "../../vendor/miko/httpturn"
import http "../../vendor/odin-http-client/odin/http"

@(private)
Decision_Exchange :: struct {
 ex: ^Exchange,
 run: ^policy.Decision_Run,
 grant: ^policy.Decision_Grant,
 route: policy.Decision_Route,
 controls: policy.Decision_Source,
 origin: string,
 decoder: http.Decoder,
 response: []u8,
 used: int,
 framed, closed, close_failed, peer_eof, memory_fault, transport_eof: bool,
 fd: i32,
 socket_budget: time.Duration,
 reader: Decision_Credential_Reader,
 credential: [RAW_BUF]u8,
 credential_len: int,
 credential_error: Decision_Error,
 public_wrapped: bool,
}

@(private)
decision_live :: proc(x: ^Decision_Exchange) -> bool {
 return policy.decision_route_live(x.run, x.grant, x.route)
}

@(private)
decision_external_stop :: proc(c: policy.Decision_Source) -> policy.Stop_Cause {
 if c.revoke.requested != nil && c.revoke.requested(c.revoke.ctx) { return .Revoked }
 if c.cancel.requested != nil && c.cancel.requested(c.cancel.ctx) { return .Cancelled }
 return .None
}

@(private)
decision_transport_stop :: proc(x: ^Decision_Exchange, now: u64) -> httpturn.Stop {
 cause := policy.decision_sample(x.run, x.grant, x.route.request.binding.ticket, now, decision_external_stop(x.controls))
 #partial switch cause {
 case .None: return .None
 case .Cancelled: return .Cancelled
 case .Timeout: return .Expired
 case: return .Revoked
 }
}

@(private)
decision_framing :: proc(x: ^Decision_Exchange, data: []u8) -> bool {
 offset := 0
 for {
  n, step, _ := http.decoder_feed(&x.decoder, data[offset:])
  offset += n
  if x.decoder.interim != 0 { return false }
  switch step {
  case .Head_Ready:
   // Non-200 heads are processed by the normal status gate.
   if x.decoder.head.status != 200 { return true }
   if http.decoder_begin_body(&x.decoder, x.ex.response_cap) != .None { return false }
  case .Data:
  case .Complete:
   x.framed = offset == len(data)
   return x.framed
  case .Need_More: return offset == len(data)
  case .Failed:
   x.memory_fault = x.decoder.err == .Allocation
   return false
  case .Continue: return false
  }
 }
}

@(private)
decision_receive :: proc(x: ^Decision_Exchange, data: []u8) -> bool {
 if x.response == nil { return true }
 if len(data) > len(x.response) - x.used { return false }
 x.used += copy(x.response[x.used:], data)
 return true
}

@(private)
send_typed :: proc(ex: ^Exchange, target, media_type: string, body: []u8, control: httpturn.Control, receiver: httpturn.Receiver) -> httpturn.Send_Result {
 x := ex.typed
 d := x.route.request.binding.destination
 target_valid := decision_public_target_valid(d) if ex.mode == .Public else decision_target_valid(d)
 if !target_valid || ex.counts.sends != 0 || ex.done || !decision_live(x) ||
    ex.base != d.base || ex.authority != authority_of(d.base) ||
    target != d.target || media_type != httpturn.JSON_MEDIA_TYPE || len(body) == 0 ||
    len(body) > DECISION_INPUT_CAP || control.deadline_ms != x.route.request.binding.expiry_ms ||
    control.stop == nil || receiver.head == nil || receiver.bytes == nil {
  set_latch(ex, .Other)
  return stop_result(ex)
 }
 ex.receiver = receiver
 ex.control = control
 defer {
  ex.receiver = {}
  ex.control = {deadline_ms = x.route.request.binding.expiry_ms}
  wipe_secrets(ex)
 }
 if stop_check(ex) { return stop_result(ex) }
 if ex.mode == .Public {
  if !read_public_decision_credential(x) { return stop_result(ex) }
 } else {
  if stop_check(ex) || !policy.decision_send(x.run, x.grant, x.route, now_ms(ex), decision_external_stop(x.controls)) {
   return stop_result(ex)
  }
  ex.counts.sends += 1
 }
 sent := perform_exchange(ex, target, media_type, "", body, .Bearer)
 x.transport_eof = sent.end == .Eof
 return sent
}

@(private)
decision_class :: proc(ex: ^Exchange) -> httpturn.Destination {
 return .Public if ex.mode == .Public else .Loopback
}

@(private)
send_miko_decision :: proc(ctx: rawptr, req: httpturn.Request, control: httpturn.Control, receiver: httpturn.Receiver) -> httpturn.Send_Result {
 ex := (^Exchange)(ctx)
 binding := ex.typed.route.request.binding
 if binding.destination.operation != .Decisions || binding.destination.engine != .OpenRouter ||
    req.vendor != .OpenRouter || req.provider != "openrouter" || req.destination != decision_class(ex) ||
    req.base != binding.destination.base || req.protocol_version != "" {
  set_latch(ex, .Other)
  return stop_result(ex)
 }
 return send_typed(ex, req.target, req.media_type, req.body, control, receiver)
}

@(private)
miko_typed_row :: proc(d: policy.Decision_Destination) -> (httpturn.Typed_Operation, string) {
 if d.family != .Other { return .None, "" }
 if d.engine == .TypeSafe && d.operation == .Decisions { return .SystemOne, "systemone" }
 if d.engine == .OpenRouter && d.operation == .Extractions { return .Extractions, "openrouter" }
 return .None, ""
}

@(private)
send_miko_typed :: proc(ctx: rawptr, req: httpturn.Typed_Request, control: httpturn.Control, receiver: httpturn.Receiver) -> httpturn.Send_Result {
 ex := (^Exchange)(ctx)
 d := ex.typed.route.request.binding.destination
 operation, provider := miko_typed_row(d)
 if operation == .None || req.operation != operation || req.provider != provider ||
    req.destination != decision_class(ex) || req.base != d.base || req.image_header {
  set_latch(ex, .Other)
  return stop_result(ex)
 }
 return send_typed(ex, req.target, req.media_type, req.body, control, receiver)
}
