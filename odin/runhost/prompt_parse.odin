package runhost

// Grammar and typed validation of the prompt repair opt-in. Pure: nothing is
// opened. The grant itself is parsed by flowrun.decide as for every other verb.

import ap "../agentpolicy"
import fr "../flowrun"
import ms "../modelswitch"
import rc "../recovery"
import st "../runstore"

PROMPT_LIMIT_FLAG :: "--prompt-limit"
PROMPT_CEILING_FLAG :: "--retry-step-ceiling"
PROMPT_PATH_FLAG :: "--retry-prompt"
PROMPT_ID_FLAG :: "--retry-id"
PROMPT_HEAD_FLAG :: "--if-revision"
PROMPT_RENEW_FLAG :: "--renew-steps"

// Presence is tracked apart from the value. Zero value means no opt-in.
Prompt_Options :: struct {
	limit: u64,
	ceiling: u32,
	retry_path: string, // borrowed from argv
	retry_id, retry_head: u64,
	renewal: u32,
	has_limit, has_ceiling, has_path, has_id, has_head, has_renewal: bool,
}

// Canonical unsigned decimal, zero included.
@(private)
canonical_uint :: proc(s: string) -> (u64, bool) {
	if s == "0" {
		return 0, true
	}
	return canonical_run_id(s)
}

@(private)
prompt_flag_of :: proc(op: Operation, tok: string) -> bool {
	#partial switch op {
	case .Run:
		return tok == PROMPT_LIMIT_FLAG || tok == PROMPT_CEILING_FLAG
	case .Resume:
		return tok == PROMPT_PATH_FLAG || tok == PROMPT_ID_FLAG || tok == PROMPT_HEAD_FLAG || tok == PROMPT_RENEW_FLAG
	}
	return false
}

@(private)
prompt_any_flag :: proc(tok: string) -> bool {
	return prompt_flag_of(.Run, tok) || prompt_flag_of(.Resume, tok)
}

// Remove the prompt options of one verb from rest. Without any prompt flag the
// argv is returned unchanged. A flag of the other verb, a repeat, a partial
// group or a noncanonical number is refused. With the opt-in every numeric run
// option must be canonical and L and D must be explicit.
@(private)
strip_prompt :: proc(op: Operation, rest: []string, buf: ^[32]string) -> (out: []string, o: Prompt_Options, ok: bool) {
	any := false
	for tok in rest {
		if prompt_any_flag(tok) {
			any = true
		}
	}
	if !any {
		return rest, {}, true
	}
	if len(rest) > len(buf) {
		return nil, {}, false
	}
	n := 0
	i := 0
	steps, deadline, canonical := false, false, true
	for i < len(rest) {
		tok := rest[i]
		if prompt_flag_of(op, tok) {
			// The value must exist. For run the final token is FILE.
			if i + (op == .Run ? 2 : 1) >= len(rest) {
				return nil, {}, false
			}
			v := rest[i + 1]
			switch tok {
			case PROMPT_PATH_FLAG:
				if o.has_path || len(v) == 0 || v[0] == '-' || !no_nul(v) {
					return nil, {}, false
				}
				o.has_path, o.retry_path = true, v
			case:
				number, good := canonical_run_id(v)
				if !good {
					return nil, {}, false
				}
				switch tok {
				case PROMPT_LIMIT_FLAG:
					if o.has_limit {return nil, {}, false}
					o.has_limit, o.limit = true, number
				case PROMPT_CEILING_FLAG:
					if o.has_ceiling || number > u64(fr.MAX_BUDGET) {return nil, {}, false}
					o.has_ceiling, o.ceiling = true, u32(number)
				case PROMPT_ID_FLAG:
					if o.has_id {return nil, {}, false}
					o.has_id, o.retry_id = true, number
				case PROMPT_HEAD_FLAG:
					if o.has_head {return nil, {}, false}
					o.has_head, o.retry_head = true, number
				case PROMPT_RENEW_FLAG:
					if o.has_renewal || number > u64(fr.MAX_BUDGET) {return nil, {}, false}
					o.has_renewal, o.renewal = true, u32(number)
				}
			}
			i += 2
			continue
		}
		if prompt_any_flag(tok) {
			return nil, {}, false
		}
		buf[n] = tok
		n += 1
		i += 1
		// Keep an option together with its value so a value is never read as a flag.
		switch tok {
		case "--max-steps", "--deadline-ms", PROGRESS_STALL_FLAG, PROGRESS_REPLACE_FLAG:
			if i >= len(rest) {
				return nil, {}, false
			}
			if _, good := canonical_uint(rest[i]); !good {
				canonical = false
			}
			steps = steps || tok == "--max-steps"
			deadline = deadline || tok == "--deadline-ms"
		case "--claude", "--workdir", "--home", "--model", "--allow-model":
			if i >= len(rest) {
				return nil, {}, false
			}
		case:
			continue
		}
		buf[n] = rest[i]
		n += 1
		i += 1
	}
	#partial switch op {
	case .Run:
		if !o.has_limit || !canonical || !steps || !deadline {
			return nil, {}, false
		}
	case .Resume:
		if !o.has_path || !o.has_id || !o.has_head {
			return nil, {}, false
		}
	case:
		return nil, {}, false
	}
	return buf[:n], o, true
}

// An omitted model is the fixed Claude profile model. An explicit one is kept.
@(private)
prompt_resolved_grant :: proc(g: fr.Grant) -> fr.Grant {
	out := g
	if len(out.model) == 0 {
		out.model = ms.CLAUDE_PROFILE_MODEL
	}
	return out
}

// The policy layer's own path, placement and model rule, so that nothing is
// opened for a launch it would refuse later.
@(private)
prompt_grant_ok :: proc(g: fr.Grant) -> bool {
	r := prompt_resolved_grant(g)
	return r.route == .Claude_Code && !r.standalone.active &&
	       ap.launch_inputs_ok(r.executable, r.working_dir, r.home, r.model)
}

// Typed rule shared with argv parsing. Inactive fields must be zero.
prompt_request_valid :: proc(req: Request) -> bool {
	o := req.prompt
	if o == {} {
		return true
	}
	if (!o.has_limit && o.limit != 0) || (!o.has_ceiling && o.ceiling != 0) || (!o.has_path && len(o.retry_path) != 0) ||
	   (!o.has_id && o.retry_id != 0) || (!o.has_head && o.retry_head != 0) || (!o.has_renewal && o.renewal != 0) {
		return false
	}
	if !req.has_grant || req.profile_mode || len(req.allow_model) != 0 || req.durable_window || !prompt_grant_ok(req.grant) {
		return false
	}
	#partial switch req.op {
	case .Run:
		if o.has_path || o.has_id || o.has_head || o.has_renewal || !o.has_limit || !req.progress.enabled {
			return false
		}
		if o.limit == 0 || o.limit > rc.DEFAULT_FINAL_BYTES {
			return false
		}
		return !o.has_ceiling || (o.ceiling >= req.max_steps && o.ceiling <= fr.MAX_BUDGET)
	case .Resume:
		if o.has_limit || o.has_ceiling || !o.has_path || !o.has_id || !o.has_head || req.progress.enabled {
			return false
		}
		if len(o.retry_path) == 0 || len(o.retry_path) > fr.MAX_PATH_BYTES || !no_nul(o.retry_path) {
			return false
		}
		if o.retry_id == 0 || o.retry_head == 0 || o.retry_head > st.PROMPT_MAX_REVISION {
			return false
		}
		return !o.has_renewal || (o.renewal > 0 && o.renewal <= fr.MAX_BUDGET)
	}
	return false
}
