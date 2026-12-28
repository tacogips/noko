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
 framed, closed, close_failed, peer_eof, memory_fault: bool,
 fd: i32,
 socket_budget: time.Duration,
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
decision_transport_stop :: proc(x: ^Decision_Exchange) -> httpturn.Stop {
 cause := policy.decision_sample(x.run, x.grant, x.route.request.binding.ticket,
                                now_ms(x.ex), decision_external_stop(x.controls))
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
 if len(data) > len(x.response) - x.used { return false }
 x.used += copy(x.response[x.used:], data)
 return true
}

@(private)
send_typed :: proc(ex: ^Exchange, target, media_type: string, body: []u8, receiver: httpturn.Receiver) -> httpturn.Send_Result {
 x := ex.typed
 d := x.route.request.binding.destination
 if ex.counts.sends != 0 || ex.done || !decision_live(x) ||
    !decision_target_valid(d) || ex.base != d.base || ex.authority != authority_of(d.base) ||
    target != d.target || media_type != httpturn.JSON_MEDIA_TYPE || len(body) == 0 ||
    len(body) > DECISION_INPUT_CAP || stop_check(ex) {
  set_latch(ex, .Other)
  return stop_result(ex)
 }
 if !policy.decision_send(x.run, x.grant, x.route, now_ms(ex), decision_external_stop(x.controls)) {
  return stop_result(ex)
 }
 ex.counts.sends += 1
 ex.receiver = receiver
 defer wipe_secrets(ex)
 return perform_exchange(ex, target, media_type, "", body, .Bearer)
}

@(private)
send_miko_decision :: proc(ctx: rawptr, req: httpturn.Request, control: httpturn.Control, receiver: httpturn.Receiver) -> httpturn.Send_Result {
 ex := (^Exchange)(ctx)
 binding := ex.typed.route.request.binding
 if binding.destination.operation != .Decisions || binding.destination.engine != .OpenRouter ||
    req.vendor != .OpenRouter || req.provider != "openrouter" || req.destination != .Loopback ||
    req.base != binding.destination.base || req.protocol_version != "" ||
    control.deadline_ms != binding.expiry_ms || control.stop == nil {
  set_latch(ex, .Other)
  return stop_result(ex)
 }
 ex.control = control
 return send_typed(ex, req.target, req.media_type, req.body, receiver)
}
