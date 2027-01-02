package publicturns

import "core:mem"
import "core:time"
import policy "../agentpolicy"
import "../httpturns"
import pt "../providertransport"
import http "../../vendor/odin-http-client/odin/http"

@(private)
perform_decision :: proc(d: policy.Decision_Destination, ctl: httpturns.Public_Control,
 req: http.Request, wrapper: httpturns.Decision_Connection_Wrapper, a: mem.Allocator) -> (http.Response, http.Failure, httpturns.Public_End) {
 ops := Ops{open_session, pt.reserve, pt.dialer, pt.unreserve, pt.inspect, pt.release, pt.supervise}
 return perform_decision_ops(ops, &g_gate, d, ctl, req, wrapper, a)
}

@(private)
decision_destination :: proc(d: policy.Decision_Destination) -> pt.Destination {
 if !httpturns.decision_public_target_valid(d) { return .None }
 switch d.engine {
 case .OpenRouter:
  switch d.operation {
  case .Decisions: return .OpenRouter_Decisions
  case .Extractions: return .OpenRouter_Extractions
  case .Invalid:
  }
 case .TypeSafe: return .TypeSafe_SystemOne
 case .Unspecified:
 }
 return .None
}

@(private)
decision_request_valid :: proc(d: policy.Decision_Destination, req: http.Request) -> bool {
 if req.uri != d.target || req.method != .POST || req.allow_plain || !req.auto_host ||
    req.decide == nil || req.user == nil || len(req.headers) != 2 { return false }
 if req.headers[0] != (http.Field{"Content-Type", "application/json"}) ||
    req.headers[1].name != "Authorization" { return false }
 auth := req.headers[1].value
 if len(auth) <= len("Bearer ") || auth[:len("Bearer ")] != "Bearer " ||
    !httpturns.credential_valid(transmute([]u8)auth[len("Bearer "):]) { return false }
 body, bytes := req.source.([]u8)
 l := req.limits
 return bytes && len(body) > 0 && len(body) <= httpturns.DECISION_INPUT_CAP &&
        l.max_upload == u64(len(body)) && l.max_response > 0 && l.max_response <= 1048576 &&
        l.max_error == 0 && l.max_meta == http.DEFAULT_META_CAP &&
        l.connect > 0 && l.connect <= 10 * time.Second &&
        l.request > 0 && l.request <= 60 * time.Second &&
        l.idle > 0 && l.idle <= 60 * time.Second
}

@(private)
perform_decision_ops :: proc(ops: Ops, gate: ^Gate, d: policy.Decision_Destination, ctl: httpturns.Public_Control,
 req: http.Request, wrapper: httpturns.Decision_Connection_Wrapper, a: mem.Allocator) -> (http.Response, http.Failure, httpturns.Public_End) {
 dest := decision_destination(d)
 if dest == .None || !pt.typed_uri_allowed(dest, req.uri) || !decision_request_valid(d, req) ||
    wrapper.ctx == nil || wrapper.wrap == nil ||
    ctl.deadline_ms > u64(max(i64) / pt.MS_TO_NS) {
  return {}, before_dial(.Policy_Denied), {}
 }
 return perform_destination(ops, gate, dest, "", ctl, req, wrapper, a)
}
