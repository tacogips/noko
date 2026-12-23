package sessioncli

// Replies and diagnostics of the recovery verbs. Keys are in sorted order.

import "core:strings"

// Empty for decisions that are not refusals.
refusal_text :: proc(decision: Decision) -> string {
	#partial switch decision {
	case .Refuse_Missing:              return "session not found"
	case .Refuse_Retired:              return "session is retired"
	case .Refuse_Messages_Retired:     return "cannot resume session: session messages have been retired"
	case .Refuse_Locked:               return "session execution is locked"
	case .Refuse_Exclusive_Options:    return "--cancel-interrupted and --acknowledge-interrupted are mutually exclusive"
	case .Refuse_Not_Interrupted:      return "cannot cancel session: it is not an interrupted running run"
	case .Refuse_Stale_Revision:       return "session changed since it was read; nothing was changed"
	case .Refuse_Interrupted_Ack:      return "INTERRUPTED_STEP_UNKNOWN_EFFECT: pass --acknowledge-interrupted for exactly these executions, or use --cancel-interrupted"
	case .Refuse_Continue_Pending:     return "CONTINUATION_PENDING: another continuation is waiting to be delivered"
	case .Refuse_Continue_Unsupported: return "CONTINUATION_UNSUPPORTED: the current step cannot take a continuation"
	case .Refuse_Not_Settled:          return "source session is not settled"
	case .Refuse_Unknown_Step:         return "step is not reachable in the workflow definition"
	}
	return ""
}

write_session_status :: proc(b: ^strings.Builder, id: string, status: Status, as_json: bool) {
	if as_json {
		strings.write_string(b, `{"sessionId":`)
		write_json_string(b, id)
		strings.write_string(b, `,"status":`)
		write_json_string(b, STATUS_NAMES[status])
		strings.write_string(b, "}\n")
		return
	}
	strings.write_string(b, "session ")
	strings.write_string(b, id)
	strings.write_string(b, " is ")
	strings.write_string(b, STATUS_NAMES[status])
	strings.write_byte(b, '\n')
}

// session is written only when a new session was created.
write_accepted :: proc(b: ^strings.Builder, accepted: bool, diagnostic, session: string, status: Status) {
	strings.write_string(b, `{"accepted":`)
	strings.write_string(b, "true" if accepted else "false")
	strings.write_string(b, `,"diagnostics":[`)
	if diagnostic != "" {write_json_string(b, diagnostic)}
	strings.write_byte(b, ']')
	if session != "" {
		strings.write_string(b, `,"sessionId":`)
		write_json_string(b, session)
	}
	strings.write_string(b, `,"status":`)
	write_json_string(b, STATUS_NAMES[status])
	strings.write_string(b, "}\n")
}
