package codexturn

// Pure single-writer turn transitions (design.md "Production transitions").
// No IO, no text, no allocation. One coordinator orders every call; a foreign
// ticket leaves the state unchanged. Mirrors proofs/Codexturn.lean.

import "core:strings"
import "core:unicode/utf8"
import policy "../agentpolicy"
import agent "../../vendor/miko/agent"

Phase :: enum u8 {
	New,
	Ready,
	Active,
	Stopping,
	Done,
}

State :: struct {
	ticket:    policy.Ticket,
	phase:     Phase,
	entries:   u8,
	terminals: u8,
	// First stop cause latched by stop()/observe().
	cause:     policy.Stop_Cause,
	// Failure code frozen by begin()/finish().
	code:      Code,
	events:    u32,
	bytes:     u64,
	published: bool,
	usage_ok:  bool,
	uncertain: bool,
	charged:   bool,
	unresolved: bool,
}

state_init :: proc "contextless" (ticket: policy.Ticket) -> State {
	return State{ticket = ticket, phase = .New}
}

ticket_valid :: proc "contextless" (t: policy.Ticket) -> bool {
	a := t.attempt
	return t.serial != 0 && a.run != 0 && a.generation != 0 && a.owner != 0 && a.execution != 0 && a.step != 0 && a.node != 0
}

// Facts supplied by the host from the real worker return (design item 5).
Finish_Facts :: struct {
	returned:        bool,
	receipt_present: bool,
	receipt_matches: bool,
	admission_ok:    bool,
	vendor_codex:    bool,
	spent:           bool,
	done_lifecycle:  bool,
	charged:         bool,
	attempts:        u32,
	cause:           policy.Stop_Cause,
	primary:         agent.Error_Kind,
	close:           agent.Error_Kind,
	cleanup_ok:      bool,
	verdict_ok:      bool,
	published:       bool,
	end_turn:        bool,
	output_valid:    bool,
	usage_valid:     bool,
	usage_present:   bool,
	usage_committed: bool,
	unknown_outcome: bool,
	unresolved:      bool,
	out_of_memory:   bool,
	// Final post-return stop sampled by host before publication (Lean
	// finalStop): precedence 2, after latched stop, before identity.
	final_stop:      policy.Stop_Cause,
	stop_class:      policy.Stop_Class,
	verdict:         policy.Verdict,
	output_shape_ok: bool,
}

// begin: New only. Admission failure seals one denial (Done, terminal 1)
// with zero entries; success binds Ready.
state_begin :: proc(s: ^State, ticket: policy.Ticket, admission_ok: bool, denial: Code) -> bool {
	if s == nil || s.phase != .New {
		return false
	}
	if ticket != s.ticket || ticket_valid(ticket) == false {
		s.phase = .Done
		s.terminals = 1
		s.code = .Internal
		return true
	}
	if !admission_ok {
		s.phase = .Done
		s.terminals = 1
		s.code = denial if denial != .None else Code.Denied
		return true
	}
	s.phase = .Ready
	return true
}

// enter: matching Ready only. A pending stop seals without entry. Returns the
// sole execute permission.
state_enter :: proc(s: ^State, ticket: policy.Ticket, pending_stop: policy.Stop_Cause) -> bool {
	if s == nil || s.phase != .Ready || ticket != s.ticket {
		return false
	}
	if pending_stop != .None {
		s.phase = .Done
		s.terminals = 1
		s.cause = pending_stop
		s.code = stop_code(pending_stop)
		return false
	}
	s.phase = .Active
	s.entries += 1
	return true
}

// observe: matching Active only. Validate before increment; bad delivery
// latches Stopping and refuses further progress. Cause mapping and order
// mirror proofs/Codexturn.lean step/.observe (permissionDenied first, then
// disallowed kind -> Protocol, cap overflow -> Limit, bad ordinal ->
// Protocol, refused sink -> Sink_Closed). Stopping never sets uncertain
// (Lean Inv: stopping uncertain = false); uncertainty is set at finish.
state_observe :: proc(s: ^State, ticket: policy.Ticket, ordinal: u32, kind: agent.Event_Kind, bytes: u64, sink_ok: bool) -> bool {
	if s == nil || s.phase != .Active || ticket != s.ticket {
		return false
	}
	if kind == .PermissionDenied {
		s.phase = .Stopping
		s.cause = .Permission_Denied
		return false
	}
	if !kind_allowed(kind) {
		s.phase = .Stopping
		s.cause = .Protocol
		return false
	}
	if s.events >= MAX_EVENTS || s.bytes > MAX_STREAM_BYTES || bytes > MAX_STREAM_BYTES - s.bytes {
		s.phase = .Stopping
		s.cause = .Limit
		return false
	}
	if ordinal != s.events + 1 {
		s.phase = .Stopping
		s.cause = .Protocol
		return false
	}
	if !sink_ok {
		s.phase = .Stopping
		s.cause = .Sink_Closed
		return false
	}
	s.events += 1
	s.bytes += bytes
	return true
}

kind_allowed :: proc "contextless" (k: agent.Event_Kind) -> bool {
	#partial switch k {
	case .TextDelta, .ThinkingDelta, .ResponseSnapshot, .Warning, .Usage:
		return true
	}
	return false
}

// stop: first nonempty stop seals Ready or moves Active to Stopping.
state_stop :: proc(s: ^State, ticket: policy.Ticket, cause: policy.Stop_Cause) -> bool {
	if s == nil || ticket != s.ticket || cause == .None {
		return false
	}
	#partial switch s.phase {
	case .Ready:
		s.phase = .Done
		s.terminals = 1
		s.cause = cause
		s.code = stop_code(cause)
		return true
	case .Active:
		s.phase = .Stopping
		s.cause = cause
		return true
	case:
		return false
	}
}

// state_seal: setup failure after begin but before enter (design.md). Seals a
// Ready state Done with an arbitrary code; wrong ticket/phase is inert.
state_seal :: proc(s: ^State, ticket: policy.Ticket, code: Code) -> bool {
	if s == nil || ticket != s.ticket || s.phase != .Ready {
		return false
	}
	s.phase = .Done
	s.terminals = 1
	s.code = code if code != .None else Code.Internal
	return true
}

stop_code :: proc "contextless" (c: policy.Stop_Cause) -> Code {
	switch c {
	case .Revoked, .Cancelled:
		return .Cancelled
	case .Timeout:
		return .Timeout
	case .Permission_Denied:
		return .Denied_Worker
	case .Limit:
		return .Limit
	case .Protocol:
		return .Protocol
	case .Sink_Closed:
		// Lean stopCauseToCode: sinkClosed -> internal (host ownership fault).
		return .Internal
	case .None:
		return .Failed
	}
	return .Failed
}

// finish: only matching Active/Stopping after physical return. Applies the
// success conjunction or freezes exactly one failure. sets terminal 1.
state_finish :: proc(s: ^State, ticket: policy.Ticket, f: Finish_Facts) -> bool {
	if s == nil || ticket != s.ticket || (s.phase != .Active && s.phase != .Stopping) || !f.returned {
		return false
	}
	code := classify_finish(s, f)
	s.code = code
	s.terminals = 1
	s.phase = .Done
	s.charged = f.charged
	// Lean finish: unresolved = charged && (!ok || unknown || !identityOk
	// || workerUnresolved); uncertain = unknown && !ok; usageAccepted =
	// ok && usagePresent.
	s.unresolved = f.charged && (code != .None || f.unknown_outcome || !f.receipt_matches || f.unresolved)
	s.uncertain = f.unknown_outcome && code != .None
	if code == .None {
		s.published = true
		s.usage_ok = f.usage_present
	} else {
		s.published = false
		s.usage_ok = false
	}
	// A malformed receipt returned by the actual owner terminates as failure
	// (never Done without a terminal): handled by classify -> Internal.
	return true
}

// Failure precedence mirrors Lean classifyFinish exactly:
// 1 latched stop, 2 final_stop, 3 identity/admission -> Internal
// (inconsistent_identity_maps_internal: a mismatched receipt carrying a
// worker cause must NOT leak stop_code), 4 worker cause, 5 unknown ->
// Ambiguous, 6 primary (primaryErrorToCode: EmptyResponse/Process/
// Transport/other -> Failed; a blank *text* with primary None still fails
// the success conjunction below as Unverified), 7 close/cleanup,
// 8 stop_class (Tool_Use -> Denied_Worker, other non-End_Turn ->
// Unverified), 9 verdict OOM/Protocol/Cleanup/Tool_Stop, 10 conjunction.
classify_finish :: proc(s: ^State, f: Finish_Facts) -> Code {
	if s.cause != .None {
		return stop_code(s.cause)
	}
	if f.final_stop != .None {
		return stop_code(f.final_stop)
	}
	if !f.admission_ok || !f.receipt_present || !f.receipt_matches || !f.vendor_codex {
		return .Internal
	}
	if f.cause != .None {
		return stop_code(f.cause)
	}
	if f.unknown_outcome {
		return .Ambiguous
	}
	if f.primary == .EmptyResponse {
		// Design item 7: invalid output evidence -> unverified. (Lean's
		// generic primaryErrorToCode maps emptyResponse to failed; the
		// session uses EmptyResponse as its invalid-output signal, and
		// the approved design text plus the CLI contract require
		// unverified for blank replies. Documented divergence.)
		return .Unverified
	}
	if f.primary != .None {
		#partial switch f.primary {
		case .OutOfMemory: return .Out_Of_Memory
		case .Cancelled: return .Cancelled
		case .Protocol: return .Protocol
		case .UnsupportedCapability: return .Denied_Worker
		case .Codex: return .Provider_Error
		case: return .Failed
		}
	}
	if f.close != .None || !f.cleanup_ok {
		return .Cleanup_Failed
	}
	// stop_class/verdict are explicit in new facts; fall back to legacy
	// end_turn/verdict_ok booleans only when stop_class is End_Turn or the
	// caller left both at their zero values with end_turn set (tests).
	stop_class := f.stop_class
	if stop_class == .Unknown && f.end_turn {
		stop_class = .End_Turn
	}
	if stop_class != .End_Turn {
		if stop_class == .Tool_Use {
			return .Denied_Worker
		}
		return .Unverified
	}
	if f.verdict == .Tool_Stop {
		return .Denied_Worker
	}
	if f.out_of_memory || f.verdict == .Out_Of_Memory {
		return .Out_Of_Memory
	}
	if f.verdict == .Protocol {
		return .Protocol
	}
	if f.verdict == .Cleanup_Failed {
		return .Cleanup_Failed
	}
	// Success conjunction (design item 5 + Lean factsVerifySuccess, plus
	// design's spent/Done requirements).
	verdict_ok := f.verdict_ok || f.verdict == .Ok
	success := f.spent && f.done_lifecycle && f.charged && f.attempts == 1 &&
		verdict_ok && f.published && f.output_valid && f.output_shape_ok && f.usage_valid &&
		!f.unresolved && (f.usage_committed == f.usage_present)
	if !success {
		return .Unverified
	}
	return .None
}

// --- RC3 assembly -----------------------------------------------------------

dec_digits :: proc "contextless" (v: u64) -> int {
	n := 1
	x := v
	for x >= 10 {
		x /= 10
		n += 1
	}
	return n
}

// assemble copies `base` into `dst`, optionally appending LF +
// "previous_attempt=N". Returns the text and a code. Pure, no allocation.
// Size is tested before scanning content for the oversized case.
assemble :: proc(base: string, prior_serial: u64, has_prior: bool, dst: []u8) -> (text: string, code: Code) {
	if len(base) > MAX_PROMPT_BYTES {
		return "", .Prompt_Too_Large
	}
	if has_prior && prior_serial == 0 {
		return "", .Invalid_Prompt
	}
	suffix := 0
	if has_prior {
		suffix = 1 + len("previous_attempt=") + dec_digits(prior_serial)
	}
	if len(base) + suffix > MAX_PROMPT_BYTES {
		return "", .Prompt_Too_Large
	}
	if len(base) + suffix > len(dst) {
		return "", .Prompt_Too_Large
	}
	if len(base) == 0 || !utf8.valid_string(base) || strings.contains(base, "\x00") || len(strings.trim_space(base)) == 0 {
		return "", .Invalid_Prompt
	}
	n := copy(dst, base)
	if has_prior {
		dst[n] = '\n'
		n += 1
		n += copy(dst[n:], "previous_attempt=")
		n += append_u64(dst[n:], prior_serial)
	}
	return string(dst[:n]), .None
}

append_u64 :: proc(dst: []u8, v: u64) -> int {
	tmp: [20]u8
	i := len(tmp)
	x := v
	for {
		i -= 1
		tmp[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	return copy(dst, tmp[i:])
}

// --- Pure static preflight --------------------------------------------------

model_valid :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_MODEL_BYTES {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		alnum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if !alnum && (i == 0 || (c != '.' && c != '_' && c != ':' && c != '-')) {
			return false
		}
	}
	return true
}

// Clean absolute path per agentpolicy.valid_path (2..1023 bytes).
path_clean :: proc(s: string) -> bool {
	if len(s) < 2 || len(s) > MAX_PATH_BYTES || s[0] != '/' || s[len(s) - 1] == '/' || !utf8.valid_string(s) {
		return false
	}
	start := 1
	for i in 1 ..< len(s) {
		if s[i] == 0 {
			return false
		}
		if s[i] == '/' {
			if i == start || s[start:i] == "." || s[start:i] == ".." {
				return false
			}
			start = i + 1
		}
	}
	return s[start:] != "." && s[start:] != ".."
}

below_str :: proc "contextless" (child, parent: string) -> bool {
	return len(child) > len(parent) + 1 && child[:len(parent)] == parent && child[len(parent)] == '/'
}

// Pure preflight: static fields only, no filesystem, no grant issued.
// Returns .None when the profile/mode/limits are statically admissible.
preflight_static :: proc(p: Profile, mode: policy.Output_Mode, result_cap: u64) -> Code {
	if !p.consent || !p.restricted_profile {
		return .Denied
	}
	if mode != .Text && mode != .Approved {
		return .Denied
	}
	if result_cap != MAX_RESULT_BYTES_AI && result_cap != MAX_RESULT_BYTES_WORKFLOW {
		return .Denied
	}
	if !path_clean(p.executable) || !path_clean(p.cwd) || !path_clean(p.home) || !path_clean(p.codex_home) {
		return .Denied
	}
	if !model_valid(p.model) {
		return .Denied
	}
	if !below_str(p.home, p.cwd) || !below_str(p.codex_home, p.cwd) || p.home == p.codex_home ||
	   below_str(p.codex_home, p.home) || below_str(p.home, p.codex_home) {
		return .Denied
	}
	return .None
}
