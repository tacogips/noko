package httpgrant

import "core:strings"
import "core:unicode/utf8"
import "../adapter"
import policy "../agentpolicy"
import "../httpturns"
import agent "../../vendor/miko/agent"

// Maps the actual adapter outcome and transport facts to the lifecycle facts.
// Nothing is synthesized from a successful status. A completed turn needs full
// adapter evidence, a completed stop, one open, one prompt and a clean close.
// Anything else keeps its own failure class and can never classify as Ok.
@(private)
facts_of :: proc(out: ^adapter.Step_Outcome, f: httpturns.Facts, limit: u64) -> (facts: policy.Finish_Facts, usage: agent.Usage) {
	cleanup_failed := out.cleanup == .Failed || out.cleanup_failed
	m := out.miko
	// The Miko facts were copied from the real result. Without them the turn
	// cannot be proven complete, so it never classifies as Ok.
	unknown := out.unknown_outcome || m.primary_unknown || m.close_unknown
	complete := m.captured && m.published && m.attempts == 1 && m.primary == .None && m.close == .None && m.stop == .Completed && m.cause == .None
	complete &&= out.reason == .None && out.evidence == adapter.ALL_EVIDENCE && out.stop == .Completed && !cleanup_failed && !unknown && out.counts.opens == 1 && out.counts.prompts == 1 && out.counts.closes == 1
	norm, usage_ok := policy.normalize_usage(out.usage)
	// A possible write without a complete turn keeps delivery uncertain. So does
	// an unobserved Miko result after any prompt, since the reply may be partial.
	partial := f.possible_write || (!m.captured && out.counts.prompts > 0)
	facts = {
		returned        = true,
		attempts        = m.attempts if m.captured else out.counts.prompts,
		primary         = primary_of(m, out),
		close           = close_of(m, out, cleanup_failed),
		unknown_outcome = unknown || (partial && !complete),
		stop_class      = stop_class_of(m.stop if m.captured else .Absent, complete),
		output_valid    = complete && text_valid(out.result_text, limit),
		usage_valid     = usage_ok,
		usage_present   = card(norm.present) > 0,
		final_stop      = stop_of(out.reason, m.cause),
	}
	return facts, norm
}

// The first Miko error of the turn. The prompt diagnostic backs it up when the
// core result carried none. Neither is derived from the reason.
@(private)
primary_of :: proc "contextless" (m: adapter.Miko_Facts, out: ^adapter.Step_Outcome) -> agent.Error_Kind {
	if m.primary != .None {
		return m.primary
	}
	return out.turn_kind
}

@(private)
close_of :: proc "contextless" (m: adapter.Miko_Facts, out: ^adapter.Step_Outcome, failed: bool) -> agent.Error_Kind {
	if m.close != .None {
		return m.close
	}
	if out.cleanup_kind != .None {
		return out.cleanup_kind
	}
	// A failed cleanup with no observed kind stays a failure.
	return .Internal if failed else .None
}

// The settled reason wins, because settle_http rewrites timeouts and revocation.
// The recorded adapter cause covers a stop that left no distinct reason.
@(private)
stop_of :: proc "contextless" (reason: adapter.Reason, cause: adapter.Stop_Cause) -> policy.Stop_Cause {
	#partial switch reason {
	case .Cancelled:
		return .Cancelled
	case .Sink_Closed:
		return .Sink_Closed
	case .Timed_Out:
		return .Timeout
	case .Permission_Denied:
		return .Permission_Denied
	case .Output_Exceeded:
		return .Limit
	}
	switch cause {
	case .None:
		return .None
	case .Host_Cancel:
		return .Cancelled
	case .Sink_Closed:
		return .Sink_Closed
	case .Deadline:
		return .Timeout
	case .Output_Limit, .Event_Limit:
		return .Limit
	case .Permission_Denied:
		return .Permission_Denied
	}
	return .None
}

@(private)
stop_class_of :: proc "contextless" (stop: adapter.Stop_Class, complete: bool) -> policy.Stop_Class {
	if complete {
		return .End_Turn
	}
	#partial switch stop {
	case .Truncated:
		return .Max_Tokens
	case .Refused:
		return .Refusal
	case .Tool:
		return .Tool_Use
	}
	return .Unknown
}

// Validated final text. Nonblank UTF-8 without NUL within the granted bytes.
@(private)
text_valid :: proc(text: string, limit: u64) -> bool {
	if len(text) == 0 || u64(len(text)) > limit || !utf8.valid_string(text) || strings.contains(text, "\x00") {
		return false
	}
	return len(strings.trim_space(text)) != 0
}
