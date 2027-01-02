package runhost

// Host side of the durable boolean question (R2-F2 / RC2). Every decision is
// made by runstate prepare and committed through the ordinary append path:
//   park_one      commit Park for the sole unissued reservation
//   answer_one    commit the one answer of a verified continue
// Nothing here launches a worker. A launch still needs a freshly committed
// Dispatch and its one-use Right (see dispatch_one).

import rs "../runstate"
import st "../runstore"

// Stable question ID: lowercase hex of the canonical key bytes followed by
// the eight-byte little-endian park revision. It grants no authority.
@(private)
question_token :: proc(key: rs.Key, revision: u64) -> (out: [QUESTION_ID_HEX_BYTES]u8) {
	raw: [st.KEY_BYTES + 8]u8
	kb := st.key_bytes(key)
	copy(raw[:st.KEY_BYTES], kb[:])
	for i in 0 ..< 8 {
		raw[st.KEY_BYTES + i] = u8((revision >> uint(8 * i)) & 255)
	}
	_ = hex_lower(out[:], raw[:])
	return
}

// Commit Park for the reservation. Returns false when the report is set.
@(private)
park_one :: proc(s: ^Session, key: rs.Key, out: ^Report) -> bool {
	sample, lost := current_sample(s)
	adv := advance(s, sample, {event = {op = .Park, key = key}}, lost)
	if adv == .Error || adv == .Unknown {
		return false
	}
	if adv != .Committed {
		report_error(out, "internal")
		return false
	}
	return true
}

// Verified continue: the supplied ID and revision must name the pending
// question of this exact head. Anything else is stale and changes nothing.
@(private)
question_matches :: proc(s: ^Session) -> bool {
	return answer_names_question(s.head, s.plan, s.req.question_id, u64(s.req.if_revision))
}

// Commit the answer on the parked key. The same reservation then carries the
// typed input and no second Reserve or budget charge happens.
@(private)
answer_one :: proc(s: ^Session, out: ^Report) -> bool {
	q, pending := rs.pending_question(s.head, s.plan)
	if !pending {
		report_error(out, "stale_question")
		return false
	}
	// The answer is consumed only against the frozen source and pin that
	// declared the question. Loss or substitution commits nothing.
	if !recheck_plan_material(s) {
		report_error(out, "corrupt_validate")
		return false
	}
	sample, lost := current_sample(s)
	op := rs.Operation.Answer_True if s.req.answer else rs.Operation.Answer_False
	// Only the crash driver binds a barrier. Nothing is committed yet.
	hit_barrier(s, .Before_Answer)
	// The composed caller needs a live source at the Answer commit. A
	// stop or expiry after its admission cannot consume the pending option.
	if s.guard != nil && s.guard.root_inode != 0 {
		sample, lost = current_sample(s)
		if stop_wins(s, sample, lost) {
			report_error(out, "stale_question")
			return false
		}
	}
	adv := advance(s, sample, {event = {op = op, key = q.key}}, lost)
	switch adv {
	case .Committed:
		return true
	case .Error, .Unknown:
		return false
	case .Idle, .Frozen, .Stale:
		report_error(out, "stale_question")
		return false
	}
	return false
}

@(private)
render_pending :: proc(b: ^Builder, v: View) {
	tok := question_token(v.pending_key, v.pending_revision)
	bput(b, ",\"pending_question\":{\"id\":\"")
	bput(b, string(tok[:]))
	bput(b, "\",\"revision\":\"")
	bput_u64(b, v.pending_revision)
	bput(b, "\",\"key\":")
	bput_key(b, v.pending_key)
	bput(b, ",\"prompt\":\"")
	for i in 0 ..< v.pending_prompt_len {
		ch: [1]u8
		ch[0] = v.pending_prompt[i]
		if ch[0] == '"' || ch[0] == '\\' {
			bput(b, "\\")
		}
		bput(b, string(ch[:]))
	}
	bput(b, "\",\"response\":\"boolean\"}")
}
