package agentquota

// Reply is borrowed only for acquire. Its ticket binds the authenticated
// response to the exact selected request; observations have explicit presence.
Reply :: struct {
 ticket: Ticket,
 status: Code,
 observed_ms: Optional_U64,
 bytes: []u8,
}
Input :: struct {
 transport: Transport,
 reply: Reply,
}

// acquire owns a physical slot until settlement, even if selection changes.
// Unsupported transports and undecoded successful documents fail closed.
acquire :: proc(r: ^Reader, ticket: Ticket, input: Input) -> Outcome {
 if r == nil { return Outcome{code = .Invalid} }
 index, code := claim(r, ticket)
 if code != .Ok { return Outcome{code = code} }
 stop := checkpoint(r, index, ticket)
 if stop != .In_Progress { return finish(r, index, ticket, Outcome{code = stop}) }
 result := Outcome{code = .Invalid}
 if input.transport == ticket.key.transport {
  if input.transport == .Response {
   if input.reply.ticket != ticket {
    result.code = .Mismatched_Response
   } else if len(input.reply.bytes) > 65536 {
    result.code = .Oversize
   } else {
    #partial switch input.reply.status {
    case .Missing_Auth, .Unauthorized, .Rate_Limited, .Unsupported, .Temporary:
     result.code = input.reply.status
    case .Ok:
     // Sample receipt at complete input, before parsing. Settlement samples
     // again and fences cancellation, expiry and supersession.
     slot := &r.slots[index]
     received, receipt_code := receipt_checkpoint(r, index, ticket)
     if receipt_code != .In_Progress { result.code = receipt_code
     } else {
      observed, valid := observation(received, input.reply.observed_ms, {}, false)
      if !valid { result.code = .Malformed
      } else if ticket.key.route == .Claude {
       result = claude_decode(input.reply.bytes, ticket.key, observed, received, slot.request.max_age_ms)
      } else if ticket.key.route == .Codex {
       result = codex_decode(input.reply.bytes, ticket.key, input.reply.observed_ms, received, slot.request.max_age_ms)
      } else if ticket.key.route == .Gemini || ticket.key.route == .Antigravity {
       result = gemini_decode(input.reply.bytes, ticket.key, observed, received, slot.request.max_age_ms)
      } else if ticket.key.route == .Muse {
       result = muse_decode(input.reply.bytes, ticket.key, input.reply.observed_ms, received, slot.request.max_age_ms)
      } else if ticket.key.route == .Kiro {
       result = kiro_decode(input.reply.bytes, ticket.key, observed, received, slot.request.max_age_ms)
      } else { result.code = .Malformed }
     }
    }
   }
  } else if input.transport == .Process {
   // Process bridge remains unavailable until owned launch and cleanup exist.
   result.code = .Unavailable
  }
 }
 return finish(r, index, ticket, result)
}
