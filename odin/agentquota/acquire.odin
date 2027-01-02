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
     result = decode_reply(r, index, ticket, input.reply.bytes, input.reply.observed_ms)
    }
   }
  } else if input.transport == .Process {
   result = acquire_process(r, index, ticket)
  }
 }
 // Preserve a detected failure across the final clock sample. Supersession
 // and an already latched stop still take precedence in latch_failure.
 if result.code != .Ok && result.code != .Superseded {
  latch_failure(r, index, ticket, result.code)
 }
 return finish(r, index, ticket, result)
}


@(private)
decode_reply :: proc(r: ^Reader, index: int, ticket: Ticket, bytes: []u8, supplied: Optional_U64) -> Outcome {
 received, code := receipt_checkpoint(r, index, ticket)
 if code != .In_Progress { return Outcome{code = code} }
 return decode_at(r, index, ticket, bytes, supplied, received)
}

@(private)
decode_at :: proc(r: ^Reader, index: int, ticket: Ticket, bytes: []u8, supplied: Optional_U64, received: u64) -> Outcome {
 slot := &r.slots[index]
 observed, valid := observation(received, supplied, {}, false)
 if !valid { return Outcome{code = .Malformed} }
 #partial switch ticket.key.route {
 case .Claude: return claude_decode(bytes, ticket.key, observed, received, slot.request.max_age_ms)
 case .Codex: return codex_decode(bytes, ticket.key, supplied, received, slot.request.max_age_ms)
 case .Gemini, .Antigravity: return gemini_decode(bytes, ticket.key, observed, received, slot.request.max_age_ms)
 case .Muse: return muse_decode(bytes, ticket.key, supplied, received, slot.request.max_age_ms)
 case .Kiro: return kiro_decode(bytes, ticket.key, observed, received, slot.request.max_age_ms)
 }
 return Outcome{code = .Malformed}
}
