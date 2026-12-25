package flowcore

// Durable boolean question (R2-F2 / RC2). One optional member of a serial
// agent fanout's `fanoutDecl`:
//
//   "question": {"item": 1, "prompt": "Publish result?", "response": "boolean"}
//
// Only plan_compile_durable accepts it. The standalone plan_compile keeps its
// closed grammar and rejects the member as an unknown key. Nothing here
// performs an effect. The declaration is bytes in the sealed source, so every
// reader that compiles the source sees the same question.

import "core:mem"

MAX_QUESTION_PROMPT_BYTES :: 128
MAX_QUESTION_ITEM_DIGITS  :: 2

@(private) QUESTION_KEYS := [?]string{"item", "prompt", "response"}

// Compile for the persistent runhost path. A plan without a question is
// identical to the plan plan_compile returns.
plan_compile_durable :: proc(data: []u8, a: mem.Allocator) -> (plan: ^Plan, code: Code) {
	return compile(data, a, true)
}

// The question of a fanout source step, if it has one. The prompt borrows the
// plan pool and lives as long as the plan.
plan_question :: proc(p: ^Plan, source: u32) -> (item: u32, prompt: string, ok: bool) {
	if p == nil || !p.admitted || source >= u32(p.n_steps) || !p.steps[source].has_q {
		return 0, "", false
	}
	st := &p.steps[source]
	return st.q_item, plan_text(p, st.q_prompt), true
}

// True when a worker ticket of the wave opened by `source` is the questioned
// item. The caller supplies the ticket's step, wave and item.
plan_question_applies :: proc(p: ^Plan, source: u32, step, wave, item: u32) -> bool {
	if p == nil || !p.admitted || wave == 0 || source >= u32(p.n_steps) {
		return false
	}
	st := &p.steps[source]
	return st.has_q && st.succ == .Fanout && st.a == step && st.q_item == item
}

@(private)
prompt_valid :: proc(b: []u8) -> bool {
	if len(b) == 0 || len(b) > MAX_QUESTION_PROMPT_BYTES {
		return false
	}
	visible := false
	for c in b {
		if c < 0x20 || c > 0x7E {
			return false
		}
		if c != ' ' {
			visible = true
		}
	}
	return visible
}

// Exactly one decimal integer token, no sign, fraction, exponent or leading
// zero. The range check against the item count happens in bind_question.
@(private)
item_token :: proc(tok: string) -> (v: u32, ok: bool) {
	if len(tok) == 0 || len(tok) > MAX_QUESTION_ITEM_DIGITS || (len(tok) > 1 && tok[0] == '0') {
		return 0, false
	}
	for i in 0 ..< len(tok) {
		c := tok[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + u32(c - '0')
	}
	return v, true
}

// The `{` has not been consumed. Unknown, missing and duplicate members fail.
@(private)
parse_question :: proc(ps: ^Parser, t: ^Raw_Trans) -> bool {
	if t.has_q || !popen(ps, '{') {
		return false
	}
	seen: u32
	for {
		k, st := pnext_key(ps, QUESTION_KEYS[:], &seen)
		if st == .Bad {
			return false
		}
		if st == .End {
			break
		}
		switch k {
		case 0:
			v, ok := item_token(ptoken(ps))
			if !ok {
				return false
			}
			t.q_item = v
		case 1:
			p := ps.p
			room := p.pool[p.pool_len:]
			n, good := pdecode(ps, room[:min(len(room), MAX_QUESTION_PROMPT_BYTES)])
			if !good || !prompt_valid(room[:n]) {
				return false
			}
			t.q_prompt = Span{u32(p.pool_len), u32(n)}
			p.pool_len += n
		case 2:
			buf: [16]u8
			n, good := pdecode(ps, buf[:])
			if !good || string(buf[:n]) != "boolean" {
				return false
			}
		}
	}
	if seen != 7 {
		return false
	}
	t.has_q = true
	return true
}

// Cross checks that need the resolved graph: the item exists, the fanout is
// serial, the worker is an agent and the plan has at most one question.
@(private)
bind_question :: proc(ps: ^Parser, st: ^Step, t: ^Raw_Trans, worker: u32) -> bool {
	p := ps.p
	if t.q_item >= t.n_items || t.conc != 1 || p.nodes[p.steps[worker].node].kind != .Agent {
		return false
	}
	for i in 0 ..< p.n_steps {
		if &p.steps[i] != st && p.steps[i].has_q {
			return false
		}
	}
	st.has_q, st.q_item, st.q_prompt = true, t.q_item, t.q_prompt
	return true
}
