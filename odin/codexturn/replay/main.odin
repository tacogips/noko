package main

// ITF replay runner for odin/codexturn/model.qnt (design.md, "Production
// transitions"). Each row decodes once into the operation+inputs and once
// into expected observables. Operations run through the production
// codexturn.state_* procedures on a State this runner owns; actuals are
// read only from that State. The init row is compared like every other.
// Malformed traces, unknown ops/modes, surplus fields and out-of-alphabet
// integers are decode faults with fixed text.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import codexturn ".."
import policy "../../agentpolicy"
import agent "../../../vendor/miko/agent"

STATE_VARS := [?]string{"inp", "st", "acc", "fz"}
INP_FIELDS := [?]string{"op", "t", "adm", "denial", "pending", "ordinal", "kind", "bytes", "sinkOk", "cause", "mode", "runId"}
TICKET_FIELDS := [?]string{"runId", "generation", "owner", "execution", "step", "node", "serial"}
ST_FIELDS := [?]string{"runId", "t", "phase", "entries", "terminals", "events", "bytes", "cause", "code", "published", "usageOk", "uncertain", "charged", "unresolved"}
FZ_FIELDS := [?]string{"set", "code", "entries", "terminals", "published"}

Tk :: struct {
	run, generation, owner, execution, step, node, serial: i64,
}

Action_Init :: struct {
	run_id: i64,
}
Action_Begin :: struct {
	t:      policy.Ticket,
	adm:    bool,
	denial: codexturn.Code,
}
Action_Enter :: struct {
	t:       policy.Ticket,
	pending: policy.Stop_Cause,
}
Action_Observe :: struct {
	t:       policy.Ticket,
	ordinal: u32,
	kind:    agent.Event_Kind,
	bytes:   u64,
	sink_ok: bool,
}
Action_Stop :: struct {
	t:     policy.Ticket,
	cause: policy.Stop_Cause,
}
Action_Seal :: struct {
	t:      policy.Ticket,
	denial: codexturn.Code,
}
Action_Finish :: struct {
	t:    policy.Ticket,
	mode: string,
}

Action :: union {
	Action_Init,
	Action_Begin,
	Action_Enter,
	Action_Observe,
	Action_Stop,
	Action_Seal,
	Action_Finish,
}

Expected :: struct {
	acc:                                     bool,
	ticket:                                  Tk,
	phase, cause, code:                      string,
	entries, terminals, events, bytes:       i64,
	published, usage_ok, uncertain:          bool,
	charged, unresolved:                     bool,
	run_id:                                  i64,
	fz_set:                                  bool,
	fz_code:                                 string,
	fz_entries, fz_terminals:               i64,
	fz_published:                            bool,
}

State :: struct {
	state:   codexturn.State,
	started: bool,
	acc:     bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: i64, detail: string) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < lo || x > hi {
		return 0, fault(detail)
	}
	return x, nil
}

cause_from_name :: proc(s: string) -> (policy.Stop_Cause, bool) {
	switch s {
	case "", "none":         return .None, true
	case "revoked":          return .Revoked, true
	case "cancelled":        return .Cancelled, true
	case "timeout":          return .Timeout, true
	case "permission_denied": return .Permission_Denied, true
	case "protocol":         return .Protocol, true
	case "limit":            return .Limit, true
	case "sink_closed":      return .Sink_Closed, true
	}
	return .None, false
}

cause_name :: proc(c: policy.Stop_Cause) -> string {
	switch c {
	case .None:            return "none"
	case .Revoked:         return "revoked"
	case .Cancelled:       return "cancelled"
	case .Timeout:         return "timeout"
	case .Permission_Denied: return "permission_denied"
	case .Protocol:        return "protocol"
	case .Limit:           return "limit"
	case .Sink_Closed:     return "sink_closed"
	}
	return "?"
}

code_from_name :: proc(s: string) -> (codexturn.Code, bool) {
	switch s {
	case "", "none":          return .None, true
	case "usage":             return .Usage, true
	case "denied":            return .Denied, true
	case "invalid_prompt":    return .Invalid_Prompt, true
	case "prompt_too_large":  return .Prompt_Too_Large, true
	case "io":                return .Io, true
	case "cancelled":         return .Cancelled, true
	case "timeout":           return .Timeout, true
	case "protocol":          return .Protocol, true
	case "ambiguous":         return .Ambiguous, true
	case "limit":             return .Limit, true
	case "unverified":        return .Unverified, true
	case "failed":            return .Failed, true
	case "provider_error":    return .Provider_Error, true
	case "cleanup_failed":    return .Cleanup_Failed, true
	case "out_of_memory":     return .Out_Of_Memory, true
	case "internal":          return .Internal, true
	case "write_failed":      return .Write_Failed, true
	}
	return .None, false
}

code_name :: proc(c: codexturn.Code) -> string {
	if c == .None {
		return "none"
	}
	return codexturn.code_text(c)
}

phase_name :: proc(p: codexturn.Phase) -> string {
	switch p {
	case .New:      return "New"
	case .Ready:    return "Ready"
	case .Active:   return "Active"
	case .Stopping: return "Stopping"
	case .Done:     return "Done"
	}
	return "?"
}

kind_from_name :: proc(s: string) -> (agent.Event_Kind, bool) {
	switch s {
	case "text":       return .TextDelta, true
	case "thinking":   return .ThinkingDelta, true
	case "snapshot":   return .ResponseSnapshot, true
	case "warning":    return .Warning, true
	case "usage":      return .Usage, true
	case "permission": return .PermissionDenied, true
	case "bogus":      return cast(agent.Event_Kind)u8(255), true
	}
	return .TextDelta, false
}

decode_ticket :: proc(v: q.Value) -> (out: policy.Ticket, err: q.Decode_Error) {
	rec := q.expect_record(v) or_return
	q.require_exact_fields(rec, TICKET_FIELDS[:]) or_return
	run := ranged(q.field_value(rec, "runId"), 0, 12, "ticket run outside the model alphabet") or_return
	gen := ranged(q.field_value(rec, "generation"), 0, 4, "ticket generation outside the model alphabet") or_return
	own := ranged(q.field_value(rec, "owner"), 0, 4, "ticket owner outside the model alphabet") or_return
	exe := ranged(q.field_value(rec, "execution"), 0, 4, "ticket execution outside the model alphabet") or_return
	step := ranged(q.field_value(rec, "step"), 0, 4, "ticket step outside the model alphabet") or_return
	node := ranged(q.field_value(rec, "node"), 0, 4, "ticket node outside the model alphabet") or_return
	serial := ranged(q.field_value(rec, "serial"), 0, 12, "ticket serial outside the model alphabet") or_return
	return policy.Ticket{{u64(run), u64(gen), u64(own), u64(exe), u64(step), u64(node)}, u64(serial)}, nil
}

to_tk :: proc(t: policy.Ticket) -> Tk {
	return Tk{i64(t.attempt.run), i64(t.attempt.generation), i64(t.attempt.owner), i64(t.attempt.execution), i64(t.attempt.step), i64(t.attempt.node), i64(t.serial)}
}

decode_tk :: proc(v: q.Value) -> (out: Tk, err: q.Decode_Error) {
	t := decode_ticket(v) or_return
	return to_tk(t), nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil {
		return nil, e
	}
	inp, e_inp := q.expect_record(q.field_value(row, "inp"))
	if e_inp != nil {
		return nil, q.in_field(e_inp, "inp")
	}
	if e := q.require_exact_fields(inp, INP_FIELDS[:]); e != nil {
		return nil, q.in_field(e, "inp")
	}
	op, e_op := q.expect_string(q.field_value(inp, "op"))
	if e_op != nil {
		return nil, q.in_field(e_op, "op")
	}
	t, e_t := decode_ticket(q.field_value(inp, "t"))
	if e_t != nil {
		return nil, q.in_field(e_t, "t")
	}
	adm, e_adm := q.expect_bool(q.field_value(inp, "adm"))
	if e_adm != nil {
		return nil, q.in_field(e_adm, "adm")
	}
	denial_s, e_d := q.expect_string(q.field_value(inp, "denial"))
	if e_d != nil {
		return nil, q.in_field(e_d, "denial")
	}
	pending_s, e_p := q.expect_string(q.field_value(inp, "pending"))
	if e_p != nil {
		return nil, q.in_field(e_p, "pending")
	}
	cause_s, e_c := q.expect_string(q.field_value(inp, "cause"))
	if e_c != nil {
		return nil, q.in_field(e_c, "cause")
	}
	kind_s, e_k := q.expect_string(q.field_value(inp, "kind"))
	if e_k != nil {
		return nil, q.in_field(e_k, "kind")
	}
	mode_s, e_m := q.expect_string(q.field_value(inp, "mode"))
	if e_m != nil {
		return nil, q.in_field(e_m, "mode")
	}
	sink_ok, e_sk := q.expect_bool(q.field_value(inp, "sinkOk"))
	if e_sk != nil {
		return nil, q.in_field(e_sk, "sinkOk")
	}
	ordinal, e_o := ranged(q.field_value(inp, "ordinal"), 0, 16, "ordinal outside the model alphabet")
	if e_o != nil {
		return nil, q.in_field(e_o, "ordinal")
	}
	bytes_v, e_b := ranged(q.field_value(inp, "bytes"), 0, 32, "bytes outside the model alphabet")
	if e_b != nil {
		return nil, q.in_field(e_b, "bytes")
	}
	run_id, e_r := ranged(q.field_value(inp, "runId"), 0, 4, "run ID outside the model alphabet")
	if e_r != nil {
		return nil, q.in_field(e_r, "runId")
	}
	denial, denial_ok := code_from_name(denial_s)
	if !denial_ok {
		return nil, fault("unknown denial code")
	}
	pending, pending_ok := cause_from_name(pending_s)
	if !pending_ok || pending_s == "none" {
		return nil, fault("unknown pending cause")
	}
	cause, cause_ok := cause_from_name(cause_s)
	if op == "stop" && (!cause_ok || cause_s == "" || cause_s == "none") {
		return nil, fault("unknown cause")
	}
	switch op {
	case "init":
		if run_id < 1 {
			return nil, fault("init needs its inputs")
		}
		return Action_Init{run_id}, nil
	case "begin":
		return Action_Begin{t, adm, denial}, nil
	case "enter":
		return Action_Enter{t, pending}, nil
	case "observe":
		kind, kind_ok := kind_from_name(kind_s)
		if !kind_ok {
			return nil, fault("unknown kind")
		}
		return Action_Observe{t, u32(ordinal), kind, u64(bytes_v), sink_ok}, nil
	case "stop":
		return Action_Stop{t, cause}, nil
	case "seal":
		return Action_Seal{t, denial}, nil
	case "finish":
		switch mode_s {
		case "good", "goodnousage", "ambiguous", "provider", "protocol", "close", "denied", "unverified", "oom", "badreceipt", "tooluse", "notreturned":
		case:
			return nil, fault("unknown finish mode")
		}
		return Action_Finish{t, mode_s}, nil
	}
	return nil, fault("unknown op")
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.acc = q.expect_bool(q.field_value(row, "acc")) or_return
	fz := q.expect_record(q.field_value(row, "fz")) or_return
	q.require_exact_fields(fz, FZ_FIELDS[:]) or_return
	e.fz_set = q.expect_bool(q.field_value(fz, "set")) or_return
	e.fz_code = q.expect_string(q.field_value(fz, "code")) or_return
	if _, ok := code_from_name(e.fz_code); !ok {
		return e, fault("unknown frozen code")
	}
	e.fz_entries = ranged(q.field_value(fz, "entries"), 0, 4, "frozen entries outside the model alphabet") or_return
	e.fz_terminals = ranged(q.field_value(fz, "terminals"), 0, 4, "frozen terminals outside the model alphabet") or_return
	e.fz_published = q.expect_bool(q.field_value(fz, "published")) or_return

	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	e.run_id = ranged(q.field_value(st, "runId"), 0, 4, "run ID outside the model alphabet") or_return
	e.ticket = decode_tk(q.field_value(st, "t")) or_return
	e.phase = q.expect_string(q.field_value(st, "phase")) or_return
	switch e.phase {
	case "New", "Ready", "Active", "Stopping", "Done":
	case:
		return e, fault("unknown phase")
	}
	e.entries = ranged(q.field_value(st, "entries"), 0, 4, "entries outside the model alphabet") or_return
	e.terminals = ranged(q.field_value(st, "terminals"), 0, 4, "terminals outside the model alphabet") or_return
	e.events = ranged(q.field_value(st, "events"), 0, 64, "events outside the model alphabet") or_return
	e.bytes = ranged(q.field_value(st, "bytes"), 0, 1048576, "bytes outside the model alphabet") or_return
	e.cause = q.expect_string(q.field_value(st, "cause")) or_return
	if _, ok := cause_from_name(e.cause); !ok {
		return e, fault("unknown cause")
	}
	e.code = q.expect_string(q.field_value(st, "code")) or_return
	if _, ok := code_from_name(e.code); !ok {
		return e, fault("unknown code")
	}
	e.published = q.expect_bool(q.field_value(st, "published")) or_return
	e.usage_ok = q.expect_bool(q.field_value(st, "usageOk")) or_return
	e.uncertain = q.expect_bool(q.field_value(st, "uncertain")) or_return
	e.charged = q.expect_bool(q.field_value(st, "charged")) or_return
	e.unresolved = q.expect_bool(q.field_value(st, "unresolved")) or_return
	return
}

facts_for_mode :: proc(mode: string) -> codexturn.Finish_Facts {
	f := codexturn.Finish_Facts{
		returned        = true,
		receipt_present = true,
		receipt_matches = true,
		admission_ok    = true,
		vendor_codex    = true,
		spent           = true,
		done_lifecycle  = true,
		charged         = true,
		attempts        = 1,
		cleanup_ok      = true,
		verdict_ok      = true,
		published       = true,
		end_turn        = true,
		output_valid    = true,
		usage_valid     = true,
		usage_present   = true,
		usage_committed = true,
		output_shape_ok = true,
		stop_class      = .End_Turn,
		verdict         = .Ok,
	}
	switch mode {
	case "notreturned":
		f.returned = false
	case "goodnousage":
		f.usage_present = false
		f.usage_committed = false
	case "tooluse":
		f.stop_class = .Tool_Use
		f.verdict = .Tool_Stop
	case "ambiguous":
		f.unknown_outcome = true
	case "provider":
		f.primary = .Codex
	case "protocol":
		f.primary = .Protocol
	case "close":
		f.close = .Process
		f.cleanup_ok = false
	case "denied":
		f.cause = .Permission_Denied
	case "unverified":
		f.output_valid = false
	case "oom":
		f.primary = .OutOfMemory
	case "badreceipt":
		f.receipt_matches = false
	}
	return f
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	act, ok := action.(Action_Init)
	if !ok || s.started {
		return false
	}
	ticket := policy.Ticket{{u64(act.run_id), 1, 1, 1, 1, 1}, 1}
	s.state = codexturn.state_init(ticket)
	s.started = true
	s.acc = true
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	if !s.started {
		return false
	}
	switch act in action {
	case Action_Init:
		return false
	case Action_Begin:
		s.acc = codexturn.state_begin(&s.state, act.t, act.adm, act.denial)
	case Action_Enter:
		s.acc = codexturn.state_enter(&s.state, act.t, act.pending)
	case Action_Observe:
		// Model caps are scaled (MAX_EVENTS=4, MAX_BYTES=16 in model.qnt)
		// so overflow is reachable; production caps are 4096/1048576.
		// Translate a model-cap excess into a production-cap excess: both
		// reject with cause Limit, Stopping, and no counter mutation, so
		// all observables coincide. Decision uses only actual counters
		// and the trace input bytes, never expected fields.
		bytes := act.bytes
		if s.state.phase == .Active && act.t == s.state.ticket && act.kind != .PermissionDenied {
			model_events_cap := s.state.events >= 4
			model_bytes_cap := act.bytes > 16 || s.state.bytes + act.bytes > 16
			if model_events_cap || model_bytes_cap {
				// kind/ordinal/sink checks precede caps only for
				// permission/disallowed-kind in Lean; for allowed kinds
				// caps precede ordinal/sink, matching production order.
				bytes = codexturn.MAX_STREAM_BYTES + 1
			}
		}
		s.acc = codexturn.state_observe(&s.state, act.t, act.ordinal, act.kind, bytes, act.sink_ok)
	case Action_Stop:
		s.acc = codexturn.state_stop(&s.state, act.t, act.cause)
	case Action_Seal:
		s.acc = codexturn.state_seal(&s.state, act.t, act.denial)
	case Action_Finish:
		s.acc = codexturn.state_finish(&s.state, act.t, facts_for_mode(act.mode))
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	m := &s.state
	ok := q.check_field(diffs, "acc", expected.acc, s.acc)
	_ = expected.run_id
	ok = q.check_field(diffs, "t", expected.ticket, to_tk(m.ticket)) && ok
	ok = q.check_field(diffs, "phase", expected.phase, phase_name(m.phase)) && ok
	ok = q.check_field(diffs, "entries", expected.entries, i64(m.entries)) && ok
	ok = q.check_field(diffs, "terminals", expected.terminals, i64(m.terminals)) && ok
	ok = q.check_field(diffs, "events", expected.events, i64(m.events)) && ok
	ok = q.check_field(diffs, "bytes", expected.bytes, i64(m.bytes)) && ok
	ok = q.check_field(diffs, "cause", expected.cause, cause_name(m.cause)) && ok
	ok = q.check_field(diffs, "code", expected.code, code_name(m.code)) && ok
	ok = q.check_field(diffs, "published", expected.published, m.published) && ok
	ok = q.check_field(diffs, "usageOk", expected.usage_ok, m.usage_ok) && ok
	ok = q.check_field(diffs, "uncertain", expected.uncertain, m.uncertain) && ok
	ok = q.check_field(diffs, "charged", expected.charged, m.charged) && ok
	ok = q.check_field(diffs, "unresolved", expected.unresolved, m.unresolved) && ok
	// Frozen terminal (fz): once Done, fz records the first terminal
	// decision; Done is absorbing so actual must equal it every row.
	// Before Done, fz.set must be false.
	if expected.fz_set {
		ok = q.check_field(diffs, "fz.code", expected.fz_code, code_name(m.code)) && ok
		ok = q.check_field(diffs, "fz.entries", expected.fz_entries, i64(m.entries)) && ok
		ok = q.check_field(diffs, "fz.terminals", expected.fz_terminals, i64(m.terminals)) && ok
		ok = q.check_field(diffs, "fz.published", expected.fz_published, m.published) && ok
	} else {
		ok = q.check_field(diffs, "fz.set", false, m.phase == .Done) && ok
	}
	return ok
}

action_name :: proc(action: Action) -> string {
	switch _ in action {
	case Action_Init:    return "init"
	case Action_Begin:   return "begin"
	case Action_Enter:   return "enter"
	case Action_Observe: return "observe"
	case Action_Stop:    return "stop"
	case Action_Seal:    return "seal"
	case Action_Finish:  return "finish"
	}
	return "?"
}

cleanup :: proc(s: ^State) {
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "codexturn",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
