package runhost

// Opt-in stall policy pair for the durable run prefix (R3-F1). Both options
// come in one pair, once each, among the options and before FILE. Without the
// pair the argv is returned unchanged and parsing is exactly the legacy path.

import rp "../runprogress"

PROGRESS_STALL_FLAG :: "--stall-seconds"
PROGRESS_REPLACE_FLAG :: "--max-replacements"

Progress_Request :: struct {
	enabled: bool,
	stall_s, replacements: u64,
}

@(private)
is_progress_flag :: proc(s: string) -> bool {
	return s == PROGRESS_STALL_FLAG || s == PROGRESS_REPLACE_FLAG
}

// Remove the pair from `rest`. The last token is FILE and must stay unconsumed,
// so a pair after FILE is Usage. Duplicates, a lone option and bad values are
// Usage. The deadline is checked against the stall window by the caller.
@(private)
strip_progress :: proc(rest: []string, buf: ^[32]string) -> (out: []string, pr: Progress_Request, ok: bool) {
	any := false
	for tok in rest {
		if is_progress_flag(tok) {
			any = true
			break
		}
	}
	if !any {
		return rest, {}, true
	}
	if len(rest) > len(buf) {
		return nil, {}, false
	}
	stall_text, repl_text: string
	have_stall, have_repl := false, false
	n := 0
	i := 0
	for i < len(rest) {
		tok := rest[i]
		if !is_progress_flag(tok) {
			buf[n] = tok
			n += 1
			i += 1
			continue
		}
		// The value must exist and may not be the final token (FILE).
		if i + 2 >= len(rest) {
			return nil, {}, false
		}
		v := rest[i + 1]
		if tok == PROGRESS_STALL_FLAG {
			if have_stall {
				return nil, {}, false
			}
			have_stall = true
			stall_text = v
		} else {
			if have_repl {
				return nil, {}, false
			}
			have_repl = true
			repl_text = v
		}
		i += 2
	}
	if !have_stall || !have_repl {
		return nil, {}, false
	}
	s, s_ok := rp.parse_decimal(stall_text)
	r, r_ok := rp.parse_decimal(repl_text)
	if !s_ok || !r_ok {
		return nil, {}, false
	}
	return buf[:n], Progress_Request{enabled = true, stall_s = s, replacements = r}, true
}
